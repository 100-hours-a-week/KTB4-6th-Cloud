# 접속용 EC2(meety-v3-bastion)에서 SSM Run Command로 명령을 실행하는 공통 함수
# 클러스터 API가 비공개라 helm, kubectl은 VPC 안의 접속용 EC2에서만 닿는다(4번 네트워크 설계 6장).
export AWS_PAGER="" AWS_DEFAULT_REGION=ap-northeast-2

bastion_id() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names meety-v3-bastion \
    --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`]|[0].InstanceId' --output text
}

# 사용: run_on_bastion <제한 시간(초)> <명령 문자열>
# 명령은 root 셸에서 kubeconfig를 맞춘 뒤 실행하고, 끝날 때까지 기다려 출력과 종료 코드를 돌려준다.
run_on_bastion() {
  local timeout=$1 script=$2 id cmd params status
  id=$(bastion_id)
  [ -n "$id" ] && [ "$id" != "None" ] || { echo "접속용 EC2를 찾지 못했습니다"; return 1; }
  params=$(python3 -c 'import json,sys; print(json.dumps({"commands":["set -euo pipefail","export HOME=/root","aws eks update-kubeconfig --name meety-v3 --region ap-northeast-2 >/dev/null",sys.argv[1]],"executionTimeout":[sys.argv[2]]}))' "$script" "$timeout")
  cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --parameters "$params" --query Command.CommandId --output text)
  # 기본 waiter는 100초에서 멈추므로 직접 기다린다.
  # 보낸 직후에는 조회가 잠시 실패할 수 있어 몇 번은 다시 묻는다. 계속 실패하면(자격 증명 만료 등) 멈추지 않고 끝낸다.
  local fails=0 deadline=$((SECONDS + timeout + 120))
  while :; do
    if status=$(aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" --query Status --output text 2>&1); then
      fails=0
    else
      fails=$((fails + 1))
      if [ "$fails" -ge 6 ]; then echo "명령 상태 조회가 계속 실패합니다 (CommandId $cmd): $status"; return 1; fi
      status=Pending
    fi
    case "$status" in Pending|InProgress|Delayed) ;; *) break ;; esac
    if [ "$SECONDS" -ge "$deadline" ]; then echo "제한 시간이 지나도 끝나지 않았습니다 (CommandId $cmd)"; return 1; fi
    sleep 5
  done
  aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text
  echo "[결과] $status"
  [ "$status" = Success ]
}
