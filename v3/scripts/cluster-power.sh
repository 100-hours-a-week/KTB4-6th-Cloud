#!/usr/bin/env bash
# V3 클러스터(meety-v3)의 EC2를 0대로 줄이거나 되살린다. EKS 제어부는 멈출 수 없어 그대로 둔다(하루 약 $2.4).
# 대상: 관리형 노드 그룹(platform 2대, data-a/data-c 각 1대), Karpenter가 만든 노드, 접속용 EC2(bastion) 1대, AZ별 NAT 인스턴스 2대
# V3 NAT는 EKS 서브넷만 쓰므로 V2 staging, prod에는 영향이 없다.
# 꺼 둔 상태에서 terraform/cluster를 apply하면 크기가 코드 값으로 돌아가 일부만 켜지므로, apply 전에 on을 먼저 실행한다.
#
# 사용: ./cluster-power.sh <on|off|status> [--profile 프로필]
#   on      NAT → bastion → 노드 그룹 순서로 켜고, 노드가 Ready가 되면 Karpenter와 Argo CD 컨트롤러를 되살린다
#   off     Argo CD 컨트롤러, Karpenter 정지 → 모든 노드 비우기(PDB 확인 없이) → Karpenter 노드 → 노드 그룹 → bastion → NAT 순서로 끈다
#   status  노드 그룹, ASG 크기와 실행 중인 EC2를 보여준다
set -euo pipefail

ACTION=${1:?on, off, status 중 하나를 지정하세요}
case "$ACTION" in on|off|status) ;; *) echo "on, off, status만 가능합니다: $ACTION"; exit 1 ;; esac
if [ "${2:-}" = "--profile" ]; then export AWS_PROFILE=${3:?프로필 이름}; fi
export AWS_PAGER=""
export AWS_DEFAULT_REGION=ap-northeast-2

# run_on_bastion: 접속용 EC2에서 kubectl을 실행한다(클러스터 API가 비공개라서)
. "$(dirname "$0")/lib-bastion.sh"

CLUSTER=meety-v3
NAT_ASGS="$CLUSTER-nat-a $CLUSTER-nat-c"
BASTION_ASG=$CLUSTER-bastion
# 켤 때 되돌릴 Karpenter, Argo CD 컨트롤러 수. values/karpenter.yaml, values/argocd.yaml의 값과 맞춘다
KARPENTER_REPLICAS=2
ARGOCD_CONTROLLER_REPLICAS=1

set_asg() { # <이름> <크기>
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$1" \
    --min-size "$2" --max-size 1 --desired-capacity "$2"
}

wait_asg() { # <이름> <원하는 수>. 0이면 종료 중(Terminating:Wait 등)인 인스턴스까지 모두 사라질 때까지 기다린다
  local n q='length(AutoScalingGroups[0].Instances[?LifecycleState==`InService`])'
  [ "$2" = 0 ] && q='length(AutoScalingGroups[0].Instances)'
  # 노드 비우기에 실패하면 EKS가 PDB 때문에 15~20분 기다린 적이 있어(11-30 측정) 30분까지 기다린다
  for _ in $(seq 1 180); do
    n=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$1" --query "$q" --output text)
    [ "$n" = "$2" ] && return 0
    sleep 10
  done
  echo "$1이(가) 30분 안에 InService $2대가 되지 않았습니다"; return 1
}

# 클러스터의 관리형 노드 그룹 이름 목록. data 노드 그룹이 아직 없는 상태(apply 전)에서도 동작하도록 조회해서 쓴다
nodegroups() {
  aws eks list-nodegroups --cluster-name "$CLUSTER" --query 'nodegroups[]' --output text
}

# 켤 때 크기. terraform/cluster의 eks.tf(min/max/desired)와 맞춘다
ng_on_size() { # <노드 그룹 이름>
  case "$1" in
    "$CLUSTER-platform") echo 2 ;;
    "$CLUSTER-data-"*) echo 1 ;;
    *) echo "모르는 노드 그룹입니다: $1" >&2; return 1 ;;
  esac
}

set_ng() { # <노드 그룹 이름> <크기>. max는 켤 때 크기로 유지한다(0으로 줄 수 없다)
  local max; max=$(ng_on_size "$1")
  aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$1" \
    --scaling-config "minSize=$2,maxSize=$max,desiredSize=$2" --query 'update.id' --output text
}

# 노드 그룹이 쓰는 ASG 이름 (EKS가 만들어 이름이 정해져 있지 않다)
ng_asg() { # <노드 그룹 이름>
  aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$1" \
    --query 'nodegroup.resources.autoScalingGroups[0].name' --output text
}

karpenter_ids() {
  aws ec2 describe-instances \
    --filters "Name=tag:kubernetes.io/cluster/$CLUSTER,Values=owned" "Name=tag-key,Values=karpenter.sh/nodepool" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

bastion_running() {
  local id; id=$(bastion_id)
  [ -n "$id" ] && [ "$id" != "None" ]
}

status() {
  echo "[노드 그룹] 이름  상태  최소  원하는 수  최대  실행 중"
  for ng in $(nodegroups); do
    echo "$ng  $(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$ng" \
      --query 'nodegroup.[status, scalingConfig.minSize, scalingConfig.desiredSize, scalingConfig.maxSize]' --output text)  $(
      aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$(ng_asg "$ng")" \
      --query 'length(AutoScalingGroups[0].Instances)' --output text)"
  done
  echo "[ASG] 이름  최소  원하는 수  InService"
  # shellcheck disable=SC2086
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $NAT_ASGS "$BASTION_ASG" \
    --query 'AutoScalingGroups[].[AutoScalingGroupName, MinSize, DesiredCapacity, length(Instances[?LifecycleState==`InService`])]' --output text
  echo "[Karpenter 노드]"
  local k; k=$(karpenter_ids); echo "${k:-없음}"
}

case "$ACTION" in
  status)
    status
    ;;
  off)
    # 1. 노드를 줄이기 전에 Pod를 먼저 지운다.
    #    EKS는 노드 그룹을 줄일 때 Pod를 eviction으로 내보내며 PDB를 확인한다. 노드를 모두 끌 때는 옮겨 갈 곳이 없어
    #    PDB에 계속 막히고, 약 15분 뒤에야 강제로 종료된다(11-30 측정 18분). 전부 끄는 상황이라 PDB를 지킬 필요가 없어
    #    --disable-eviction(직접 삭제, 종료 유예 시간은 지킨다)으로 먼저 비운다.
    #    - Argo CD 컨트롤러를 먼저 멈춘다. 멈추지 않으면 selfHeal이 아래에서 줄인 Karpenter를 바로 되살린다.
    #    - Karpenter를 멈춘다. 지운 Pod가 Pending이 되면 Karpenter가 새 노드를 띄우려 하기 때문이다.
    #    - 실패해도 끄기는 계속한다. 그때는 EKS가 PDB를 지키며 기존처럼 천천히 비운다.
    if bastion_running; then
      echo "Argo CD 컨트롤러와 Karpenter를 멈추고 모든 노드를 비웁니다"
      run_on_bastion 900 '
kubectl -n argocd scale statefulset argocd-application-controller --replicas=0
kubectl -n kube-system scale deployment karpenter --replicas=0
nodes=$(kubectl get nodes -o name)
if [ -n "$nodes" ]; then
  kubectl cordon $nodes
  kubectl drain $nodes --disable-eviction --ignore-daemonsets --delete-emptydir-data --force --timeout=600s
fi
' || echo "노드 비우기에 실패했습니다. EKS가 PDB를 지키며 비우도록 계속 진행합니다"
    else
      echo "접속용 EC2가 꺼져 있어 노드 비우기를 건너뜁니다. 노드 종료가 PDB 때문에 오래 걸릴 수 있습니다"
    fi
    # 2. Karpenter가 만든 노드를 직접 지운다. Karpenter는 위에서 멈췄고, 남은 NodeClaim은 다시 켰을 때 Karpenter가 정리한다.
    k=$(karpenter_ids)
    if [ -n "$k" ]; then
      echo "Karpenter 노드를 지웁니다: $k"
      # shellcheck disable=SC2086
      aws ec2 terminate-instances --instance-ids $k --query 'TerminatingInstances[].InstanceId' --output text
    fi
    # 3. 관리형 노드 그룹을 모두 0대로 줄인다
    ngs=$(nodegroups)
    for ng in $ngs; do echo "$ng 노드 그룹을 0대로 줄입니다"; set_ng "$ng" 0; done
    for ng in $ngs; do aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$ng"; done
    # ACTIVE가 돼도 노드는 아직 종료 중일 수 있다. 실제로 내려갈 때까지 기다린 뒤 NAT를 끈다.
    for ng in $ngs; do wait_asg "$(ng_asg "$ng")" 0; done
    echo "접속용 EC2를 끕니다"
    set_asg "$BASTION_ASG" 0
    # NAT는 노드가 모두 내려간 뒤 끈다. 끄면 EKS 서브넷 기본 경로가 끊긴다(blackhole). 켤 때 새 NAT가 경로를 다시 잡는다.
    echo "NAT 인스턴스를 끕니다"
    for a in $NAT_ASGS; do set_asg "$a" 0; done
    for a in $NAT_ASGS "$BASTION_ASG"; do wait_asg "$a" 0; done
    status
    ;;
  on)
    # 노드가 부팅하며 이미지를 받고 EKS에 등록하려면 NAT가 먼저 있어야 한다
    echo "NAT 인스턴스를 켭니다"
    for a in $NAT_ASGS; do set_asg "$a" 1; done
    for a in $NAT_ASGS; do wait_asg "$a" 1; done
    echo "접속용 EC2를 켭니다"
    set_asg "$BASTION_ASG" 1
    ngs=$(nodegroups)
    for ng in $ngs; do n=$(ng_on_size "$ng"); echo "$ng 노드 그룹을 ${n}대로 늘립니다"; set_ng "$ng" "$n"; done
    for ng in $ngs; do aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$ng"; done
    wait_asg "$BASTION_ASG" 1
    # 노드 그룹이 ACTIVE여도 노드가 아직 등록 중일 수 있어, 노드 그룹 ASG의 InService 수까지 확인한다
    for ng in $ngs; do wait_asg "$(ng_asg "$ng")" "$(ng_on_size "$ng")"; done
    # off에서 멈춘 Karpenter와 Argo CD 컨트롤러를 되살린다. 이미 떠 있으면 그대로다.
    # Argo CD 컨트롤러가 뜨면 나머지는 Git 상태로 다시 맞춘다.
    echo "노드가 Ready가 되면 Karpenter와 Argo CD 컨트롤러를 되살립니다"
    run_on_bastion 900 "
kubectl wait --for=condition=Ready nodes --all --timeout=600s
kubectl -n kube-system scale deployment karpenter --replicas=$KARPENTER_REPLICAS
kubectl -n argocd scale statefulset argocd-application-controller --replicas=$ARGOCD_CONTROLLER_REPLICAS
kubectl get nodes -L worker-group,topology.kubernetes.io/zone
"
    status
    echo "Pod가 다시 뜨기까지 몇 분 더 걸립니다. 확인: kubectl -n argocd get applications (bastion에서)"
    ;;
esac
