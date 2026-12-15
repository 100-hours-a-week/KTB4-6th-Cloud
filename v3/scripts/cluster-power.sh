#!/usr/bin/env bash
# V3 클러스터(meety-v3)의 EC2를 0대로 줄이거나 되살린다. EKS 제어부는 멈출 수 없어 그대로 둔다(하루 약 $2.4).
# 대상: 관리형 노드 그룹(platform 2대, data-a/data-c 각 1대), Karpenter가 만든 노드, 접속용 EC2(bastion) 1대, AZ별 NAT 인스턴스 2대
# V3 NAT는 EKS 서브넷만 쓰므로 V2 staging, prod에는 영향이 없다.
# 꺼 둔 상태에서 terraform/cluster를 apply하면 크기가 코드 값으로 돌아가 일부만 켜지므로, apply 전에 on을 먼저 실행한다.
#
# 사용: ./cluster-power.sh <on|off|status> [--profile 프로필]
#   on      NAT → bastion → 노드 그룹 순서로 켜고, 노드 그룹 노드가 Ready가 되면 한 platform 노드에 몰린 관리 도구를 다시 배치하고
#           Karpenter와 Argo CD 컨트롤러를 되살린다. 그 뒤 MySQL(비동기 복제)이 Primary 2개로 갈라졌는지 확인하고 고친다
#   off     Argo CD 컨트롤러, Karpenter, MySQL Orchestrator 정지 → 모든 노드 비우기(PDB 확인 없이)
#           → Karpenter 노드 → 노드 그룹 → bastion → NAT 순서로 끈다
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
# off에서 0으로 줄인 Orchestrator를 CR의 수(spec.orchestrator.size)로 되돌린다.
# 오퍼레이터는 자기 설정 해시가 바뀔 때만 StatefulSet을 고치므로(1.3.0 pkg/k8s/utils.go) replicas를 손으로 바꾸면 되돌리지 않는다(12-12 확인).
# Orchestrator가 없으면 재시작한 Primary가 read-only로 남는다.
ORC_RESTORE=$(cat <<'EOF'
kubectl get perconaservermysql -A \
  -o jsonpath='{range .items[?(@.spec.orchestrator.enabled==true)]}{.metadata.namespace} {.metadata.name} {.spec.orchestrator.size}{"\n"}{end}' |
  while read -r ns name size; do kubectl -n "$ns" scale statefulset "$name-orc" --replicas="$size"; done
EOF
)

# 켤 때 platform 노드 2대 중 먼저 Ready가 된 노드에 관리 도구가 몰린다(12-14, 12-15 한 노드 29/29, 다른 노드 7/29).
# 스케줄러는 Pod를 처음 놓을 때만 자리를 고르고 나중에 옮기지 않는다. 두 노드가 모두 Ready가 된 뒤 platform 노드에 두는
# Deployment를 다시 시작해 빈 노드로 나눈다. 2개씩 띄우는 도구는 "반드시 다른 노드" 규칙이 있어(eks.tf, values/) 처음부터 나뉜다.
# 실패해도 켜기는 계속한다(몰린 채로도 동작은 한다).
PLATFORM_REBALANCE=$(cat <<'EOF'
deps=$(kubectl get deployments -A -o go-template='{{range $d := .items}}{{with $d.spec.template.spec.nodeSelector}}{{if eq (or (index . "worker-group") "") "platform"}}{{$d.metadata.namespace}}/{{$d.metadata.name}}{{"\n"}}{{end}}{{end}}{{end}}')
echo "platform 노드의 Deployment $(echo "$deps" | grep -c /)개를 다시 시작합니다"
for d in $deps; do kubectl -n "${d%%/*}" rollout restart deployment "${d#*/}" >/dev/null; done
for d in $deps; do kubectl -n "${d%%/*}" rollout status deployment "${d#*/}" --timeout=300s >/dev/null || echo "다시 시작이 끝나지 않았습니다: $d"; done
for n in $(kubectl get nodes -l worker-group=platform -o name); do echo "${n#node/} Pod $(kubectl get pods -A --field-selector spec.nodeName=${n#node/} --no-headers | wc -l)개"; done
EOF
)

# 켠 뒤 MySQL 비동기 복제 클러스터가 Primary 2개로 갈라졌으면 고친다(12-12 첫 재시작 때 발생).
# - 원인: Pod는 뜰 때 한 번만 자기 역할을 정한다(오퍼레이터 bootstrap). 0번 Pod가 먼저 떠서 옆 Pod가 없으면 자신을 Primary로 정한다.
#   마지막 Primary가 0번이 아니었으면, 나중에 뜬 그 Pod도 자기 기록이 더 많아 Primary로 남는다. 둘 다 복제 설정이 없어
#   Orchestrator가 클러스터 2개로 보고 어느 쪽도 쓰기 가능으로 바꾸지 않는다(1.3.0, 강제 승격 어노테이션도 거부된다).
# - 고치는 방법: 복제 설정이 없는 Pod 중 나머지의 기록(GTID)을 모두 가진 Pod를 Primary로 보고, 나머지 Pod를 지운다.
#   지운 Pod는 다시 뜨면서 그 Primary의 Replica로 붙는다. 기록이 서로 엇갈리면(어느 쪽도 전부를 갖지 않으면) 손대지 않고 알린다.
MYSQL_SPLIT_CHECK=$(cat <<'EOF'
sel=app.kubernetes.io/component=database,app.kubernetes.io/managed-by=percona-server-mysql-operator
crs=$(kubectl get perconaservermysql -A -o jsonpath='{range .items[?(@.spec.mysql.clusterType=="async")]}{.metadata.namespace}/{.metadata.name}/{.spec.mysql.size}/{.spec.secretsName}{"\n"}{end}')
[ -n "$crs" ] || { echo "비동기 복제 MySQL 클러스터가 없습니다"; exit 0; }
for cr in $crs; do
  IFS=/ read -r ns name size secret <<<"$cr"
  secret=${secret:-$name-secrets}
  echo "[$ns/$name] MySQL Pod ${size}개가 Ready가 되기를 기다립니다(최대 10분)"
  ready=0
  for _ in $(seq 1 60); do
    ready=$(kubectl -n "$ns" get pods -l "$sel,app.kubernetes.io/instance=$name" \
      -o jsonpath='{range .items[*]}{.status.containerStatuses[?(@.name=="mysql")].ready}{"\n"}{end}' | grep -c true || true)
    [ "$ready" -ge "$size" ] && break
    sleep 10
  done
  if [ "$ready" -lt "$size" ]; then echo "[$ns/$name] Ready ${ready}/${size}, 확인을 건너뜁니다. 직접 확인하세요"; continue; fi
  pw=$(kubectl -n "$ns" get secret "$secret" -o jsonpath='{.data.root}' | base64 -d)
  sql() { { echo "$pw"; echo "$2"; } | kubectl -n "$ns" exec -i "$1" -c mysql -- sh -c 'read -r P; MYSQL_PWD=$P mysql -uroot -N -B'; }
  # 복제 설정이 없는 Pod(자신을 Primary로 여기는 Pod)와 그 GTID
  claimed=(); declare -A gtid=()
  for pod in $(kubectl -n "$ns" get pods -l "$sel,app.kubernetes.io/instance=$name" -o jsonpath='{.items[*].metadata.name}'); do
    out=$(sql "$pod" "SELECT (SELECT COUNT(*) FROM performance_schema.replication_connection_configuration), REPLACE(@@gtid_executed, '\n', '')")
    read -r channels g <<<"$out"
    echo "[$ns/$name] $pod 복제 채널 $channels, GTID ${g:-없음}"
    if [ "$channels" = 0 ]; then claimed+=("$pod"); gtid[$pod]=$g; fi
  done
  if [ "${#claimed[@]}" -le 1 ]; then echo "[$ns/$name] Primary 1개, 정상입니다"; unset gtid; continue; fi
  primary=""
  for c in "${claimed[@]}"; do
    all=1
    for o in "${claimed[@]}"; do
      [ "$o" = "$c" ] && continue
      [ "$(sql "$c" "SELECT GTID_SUBSET('${gtid[$o]}', '${gtid[$c]}')")" = 1 ] || { all=0; break; }
    done
    if [ "$all" = 1 ]; then primary=$c; break; fi
  done
  if [ -z "$primary" ]; then
    echo "[$ns/$name] 경고: Primary가 ${#claimed[@]}개(${claimed[*]})이고 기록이 서로 엇갈립니다. 데이터 손실 위험이 있어 직접 확인해야 합니다"
    unset gtid; continue
  fi
  for o in "${claimed[@]}"; do
    [ "$o" = "$primary" ] && continue
    echo "[$ns/$name] Primary가 갈라졌습니다. $primary 를 Primary로 두고 $o 를 다시 띄워 Replica로 붙입니다"
    kubectl -n "$ns" delete pod "$o" --wait=true
  done
  unset gtid
done
EOF
)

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
    #    - MySQL Orchestrator를 멈춘다. 노드를 비우며 Primary가 먼저 내려가면 Orchestrator가 Replica를 승격시키고,
    #      그 Replica도 곧 내려가 켤 때 Primary가 갈라진다(12-04 끌 때 발생). 오퍼레이터는 replicas를 되돌리지 않아 그대로 둔다(ORC_RESTORE).
    #    - 실패해도 끄기는 계속한다. 그때는 EKS가 PDB를 지키며 기존처럼 천천히 비운다.
    if bastion_running; then
      echo "Argo CD 컨트롤러, Karpenter, MySQL Orchestrator를 멈추고 모든 노드를 비웁니다"
      run_on_bastion 900 '
kubectl -n argocd scale statefulset argocd-application-controller --replicas=0
kubectl -n kube-system scale deployment karpenter --replicas=0
kubectl get statefulsets -A -l app.kubernetes.io/component=orchestrator,app.kubernetes.io/managed-by=percona-server-mysql-operator \
  -o jsonpath='"'"'{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}'"'"' |
  while read -r ns sts; do kubectl -n "$ns" scale statefulset "$sts" --replicas=0; done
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
    # off에서 멈춘 Karpenter, Argo CD 컨트롤러, MySQL Orchestrator를 되살린다. 이미 떠 있으면 그대로다.
    # Argo CD 컨트롤러가 뜨면 나머지는 Git 상태로 다시 맞춘다. Orchestrator는 CR의 수로 직접 되살린다(ORC_RESTORE).
    echo "노드 그룹 노드가 Ready가 되면 관리 도구를 다시 배치하고 Karpenter, Argo CD 컨트롤러, MySQL Orchestrator를 되살립니다"
    # InService여도 노드가 아직 클러스터에 등록되지 않았을 수 있다. 등록 전에 kubectl wait를 부르면
    # 'no matching resources found'로 실패하므로(12-12 발생) 노드 수가 찰 때까지 먼저 기다린다.
    # 노드 그룹 노드만 센다(label eks.amazonaws.com/nodegroup). 끌 때 지운 Karpenter 노드는 Karpenter가 다시 떠서
    # 정리할 때까지 NotReady로 남아 있어, 전체 노드를 기다리면 10분 뒤 실패한다(12-14, 12-15 발생).
    want=0; for ng in $ngs; do want=$((want + $(ng_on_size "$ng"))); done
    run_on_bastion 1500 "
ng=eks.amazonaws.com/nodegroup
for _ in \$(seq 1 60); do [ \"\$(kubectl get nodes -l \$ng --no-headers 2>/dev/null | wc -l)\" -ge $want ] && break; sleep 10; done
kubectl wait --for=condition=Ready nodes -l \$ng --timeout=600s
( $PLATFORM_REBALANCE
) || echo '관리 도구 다시 배치에 실패했습니다. 켜기는 계속합니다'
kubectl -n kube-system scale deployment karpenter --replicas=$KARPENTER_REPLICAS
kubectl -n argocd scale statefulset argocd-application-controller --replicas=$ARGOCD_CONTROLLER_REPLICAS
$ORC_RESTORE
kubectl get nodes -L worker-group,topology.kubernetes.io/zone
"
    status
    echo "MySQL Primary가 갈라졌는지 확인합니다"
    run_on_bastion 1200 "$MYSQL_SPLIT_CHECK" || echo "MySQL 확인에 실패했습니다. 직접 확인하세요: kubectl get perconaservermysql -A (bastion에서)"
    echo "Pod가 다시 뜨기까지 몇 분 더 걸릴 수 있습니다. 확인: kubectl -n argocd get applications (bastion에서)"
    ;;
esac
