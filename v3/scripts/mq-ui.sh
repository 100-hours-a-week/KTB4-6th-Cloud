#!/usr/bin/env bash
# staging RabbitMQ 관리 화면을 내 컴퓨터의 http://localhost:15672 로 연다 (공개하지 않음, #112)
#   ① 접속용 EC2에서 kubectl port-forward를 띄운다 (127.0.0.1:15672 → meety-mq, 1시간 뒤 자동 종료)
#   ② 내 컴퓨터와 접속용 EC2의 15672를 SSM 포트 포워딩으로 잇는다 (Ctrl+C로 종료)
# 로그인: 관리자 계정은 `mq-ui.sh password`로 확인한다(오퍼레이터가 만든 Secret meety-mq-default-user).
#   출력은 SSM 명령 기록에 남는다. BE, AI 계정(meety_be, meety_ai)은 관리 화면 권한(tag)이 없어 로그인되지 않는다.
# BE 담당자가 요청하면 Ingress로 공개하는 방식으로 바꾼다(12-13 결정).
# 필요: AWS CLI용 Session Manager 플러그인
#
# 사용: ./mq-ui.sh [password] [--profile 프로필]
set -euo pipefail
cd "$(dirname "$0")"

CMD=open
while [ $# -gt 0 ]; do
  case "$1" in
    password) CMD=password; shift ;;
    --profile) export AWS_PROFILE=${2:?프로필 이름}; shift 2 ;;
    *) echo "알 수 없는 인자: $1"; exit 1 ;;
  esac
done
. ./lib-bastion.sh

if [ "$CMD" = password ]; then
  run_on_bastion 60 "
s=meety-mq-default-user
echo \"사용자: \$(kubectl -n staging get secret \$s -o jsonpath='{.data.username}' | base64 -d)\"
echo \"비밀번호: \$(kubectl -n staging get secret \$s -o jsonpath='{.data.password}' | base64 -d)\"
"
  exit
fi

run_on_bastion 60 "
pkill -f 'kubectl -n staging port-forward svc/meety-mq' || true
nohup timeout 3600 kubectl -n staging port-forward svc/meety-mq 15672:15672 --address 127.0.0.1 >/tmp/mq-pf.log 2>&1 &
sleep 3; cat /tmp/mq-pf.log
"
echo "http://localhost:15672 으로 접속하세요. 끝내려면 Ctrl+C"
aws ssm start-session --target "$(bastion_id)" --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["15672"],"localPortNumber":["15672"]}'
