#!/usr/bin/env bash
# Argo CD 화면을 내 컴퓨터의 https://localhost:8080 으로 연다 (prod ALB와 GitHub 로그인 전까지 임시, #110)
#   ① 접속용 EC2에서 kubectl port-forward를 띄운다 (127.0.0.1:8080 → argocd-server, 1시간 뒤 자동 종료)
#   ② 내 컴퓨터와 접속용 EC2의 8080을 SSM 포트 포워딩으로 잇는다 (Ctrl+C로 종료)
# 처음 로그인: 사용자 admin, 비밀번호는 `argocd-ui.sh password`로 확인한다. 확인 후 화면에서 비밀번호를 바꾼다.
# 필요: AWS CLI용 Session Manager 플러그인
set -euo pipefail
cd "$(dirname "$0")"
. ./lib-bastion.sh

if [ "${1:-}" = password ]; then
  # 출력은 SSM 명령 기록에 남는다. 비밀번호를 바꾼 뒤에는 이 Secret을 지운다(Argo CD 문서 권고).
  run_on_bastion 60 "kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
  exit
fi

run_on_bastion 60 "
pkill -f 'kubectl -n argocd port-forward' || true
nohup timeout 3600 kubectl -n argocd port-forward svc/argocd-server 8080:443 --address 127.0.0.1 >/tmp/argocd-pf.log 2>&1 &
sleep 3; cat /tmp/argocd-pf.log
"
echo "https://localhost:8080 으로 접속하세요 (자체 서명 인증서 경고는 무시). 끝내려면 Ctrl+C"
aws ssm start-session --target "$(bastion_id)" --document-name AWS-StartPortForwardingSession \
  --parameters '{"portNumber":["8080"],"localPortNumber":["8080"]}'
