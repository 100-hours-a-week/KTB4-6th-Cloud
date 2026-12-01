#!/usr/bin/env bash
# V3 클러스터(meety-v3)의 EC2를 0대로 줄이거나 되살린다. EKS 제어부는 멈출 수 없어 그대로 둔다(하루 약 $2.4).
# 대상: platform 노드 그룹 2대, Karpenter가 만든 노드, 접속용 EC2(bastion) 1대, AZ별 NAT 인스턴스 2대
# V3 NAT는 EKS 서브넷만 쓰므로 V2 staging, prod에는 영향이 없다.
# 꺼 둔 상태에서 terraform/cluster를 apply하면 크기가 코드 값으로 돌아가 일부만 켜지므로, apply 전에 on을 먼저 실행한다.
#
# 사용: ./cluster-power.sh <on|off|status> [--profile 프로필]
#   on      NAT → bastion → platform 노드 순서로 켜고, 노드가 Ready가 될 때까지 기다린다
#   off     Karpenter 노드 → platform 노드 → bastion → NAT 순서로 끈다
#   status  노드 그룹, ASG 크기와 실행 중인 EC2를 보여준다
set -euo pipefail

ACTION=${1:?on, off, status 중 하나를 지정하세요}
case "$ACTION" in on|off|status) ;; *) echo "on, off, status만 가능합니다: $ACTION"; exit 1 ;; esac
if [ "${2:-}" = "--profile" ]; then export AWS_PROFILE=${3:?프로필 이름}; fi
export AWS_PAGER=""
export AWS_DEFAULT_REGION=ap-northeast-2

CLUSTER=meety-v3
NODEGROUP=$CLUSTER-platform
# 켤 때 되돌릴 크기. terraform/cluster의 eks.tf(platform min/max/desired), nat.tf, bastion.tf와 맞춘다
NODEGROUP_ON="minSize=2,maxSize=2,desiredSize=2"
NODEGROUP_OFF="minSize=0,maxSize=2,desiredSize=0"
NAT_ASGS="$CLUSTER-nat-a $CLUSTER-nat-c"
BASTION_ASG=$CLUSTER-bastion

set_asg() { # <이름> <크기>
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$1" \
    --min-size "$2" --max-size 1 --desired-capacity "$2"
}

wait_asg() { # <이름> <원하는 수>. 0이면 종료 중(Terminating:Wait 등)인 인스턴스까지 모두 사라질 때까지 기다린다
  local n q='length(AutoScalingGroups[0].Instances[?LifecycleState==`InService`])'
  [ "$2" = 0 ] && q='length(AutoScalingGroups[0].Instances)'
  # 노드 종료는 Pod를 내보내느라 15~20분 걸린 적이 있어(11-30 측정, PDB 때문으로 추정) 30분까지 기다린다
  for _ in $(seq 1 180); do
    n=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$1" --query "$q" --output text)
    [ "$n" = "$2" ] && return 0
    sleep 10
  done
  echo "$1이(가) 30분 안에 InService $2대가 되지 않았습니다"; return 1
}

# platform 노드 그룹이 쓰는 ASG 이름 (EKS가 만들어 이름이 정해져 있지 않다)
ng_asg() {
  aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP" \
    --query 'nodegroup.resources.autoScalingGroups[0].name' --output text
}

karpenter_ids() {
  aws ec2 describe-instances \
    --filters "Name=tag:kubernetes.io/cluster/$CLUSTER,Values=owned" "Name=tag-key,Values=karpenter.sh/nodepool" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

status() {
  echo "[platform 노드 그룹]"
  aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP" \
    --query 'nodegroup.[status, scalingConfig.minSize, scalingConfig.desiredSize, scalingConfig.maxSize]' --output text
  echo "  실행 중인 노드: $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$(ng_asg)" \
    --query 'length(AutoScalingGroups[0].Instances)' --output text)대"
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
    # Karpenter 컨트롤러는 platform 노드에 있어 함께 꺼진다. 그 전에 Karpenter가 만든 노드를 직접 지운다.
    # 남은 NodeClaim은 다시 켰을 때 Karpenter가 인스턴스가 없는 것을 보고 정리한다.
    k=$(karpenter_ids)
    if [ -n "$k" ]; then
      echo "Karpenter 노드를 지웁니다: $k"
      # shellcheck disable=SC2086
      aws ec2 terminate-instances --instance-ids $k --query 'TerminatingInstances[].InstanceId' --output text
    fi
    echo "platform 노드 그룹을 0대로 줄입니다"
    aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP" \
      --scaling-config "$NODEGROUP_OFF" --query 'update.id' --output text
    aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP"
    # ACTIVE가 돼도 노드는 Pod를 내보내는 중일 수 있다. 실제로 내려갈 때까지 기다린 뒤 NAT를 끈다.
    wait_asg "$(ng_asg)" 0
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
    echo "platform 노드 그룹을 2대로 늘립니다"
    aws eks update-nodegroup-config --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP" \
      --scaling-config "$NODEGROUP_ON" --query 'update.id' --output text
    aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP"
    wait_asg "$BASTION_ASG" 1
    # 노드 그룹이 ACTIVE여도 노드가 아직 등록 중일 수 있어, 노드 그룹 ASG의 InService 수까지 확인한다
    wait_asg "$(ng_asg)" 2
    status
    echo "Pod가 다시 뜨기까지 몇 분 더 걸립니다. 확인: kubectl get nodes, kubectl -n argocd get applications (bastion에서)"
    ;;
esac
