#!/usr/bin/env bash
# 빈 클러스터에 Argo CD를 설치하고 루트 Application을 등록한다 (5단계 8번 배포 설계 7.2절)
# 처음 설치와, Argo CD 설정을 잘못 바꿔 Argo CD가 스스로 고치지 못할 때의 복구에만 쓴다.
# 그 밖의 변경(업그레이드 포함)은 v3/deploy/platform/ PR로 한다.
#
# 사용: v3/scripts/argocd-bootstrap.sh [Git 브랜치]
#   브랜치 기본값은 main. 값 파일과 루트 Application을 그 브랜치에서 읽는다.
#   루트 Application이 볼 브랜치는 bootstrap/root.yaml의 targetRevision이 정한다.
set -euo pipefail
cd "$(dirname "$0")"
. ./lib-bastion.sh

REF=${1:-main}
RAW="https://raw.githubusercontent.com/100-hours-a-week/KTB4-6th-Cloud/$REF/v3/deploy/platform"
# platform/apps/argocd.yaml의 targetRevision과 같아야 한다. 다르면 Argo CD가 곧바로 그 버전으로 바꾼다.
ARGOCD_CHART_VERSION=10.20.0

echo "브랜치 $REF 기준으로 Argo CD $ARGOCD_CHART_VERSION 차트를 설치합니다 (5~10분)"
run_on_bastion 1200 "
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm upgrade --install argocd argo/argo-cd --version $ARGOCD_CHART_VERSION \
  --namespace argocd --create-namespace -f $RAW/values/argocd.yaml --wait --timeout 10m
# AppProject가 먼저 있어야 루트 Application(project: platform)이 반영된다
kubectl apply -f $RAW/apps/projects.yaml
kubectl apply -f $RAW/bootstrap/root.yaml
kubectl -n argocd get applications
"
