#!/usr/bin/env bash
# V3 staging 비밀값을 Parameter Store(/meety/v3/staging)에 처음 한 번 넣는다 (5단계 9번 6.1절).
# - ESO가 meety-v3-eso-staging 역할로 이 경로만 읽는다(terraform/cluster/eso.tf).
# - 값은 Git과 Terraform state에 남기지 않으려고 스크립트로 넣는다(구축 때 결정, #112).
# - 이미 있는 이름은 건너뛴다(덮어쓰지 않는다). 값은 화면에 출력하지 않는다.
# - 값을 바꿀 때는 이 스크립트가 아니라 put-parameter --overwrite 후 secretVersion을 올리는 PR로 반영한다(9번 6.3절).
#
# 사용: ./staging-secrets.sh [--profile 프로필] [--dry-run]
#   --dry-run  넣을 이름과 출처만 보여 주고 아무것도 쓰지 않는다
set -euo pipefail

DRY_RUN=false
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) export AWS_PROFILE=${2:?프로필 이름}; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    *) echo "알 수 없는 인자: $1"; exit 1 ;;
  esac
done
export AWS_PAGER="" AWS_DEFAULT_REGION=ap-northeast-2

V2=/meety/staging
V3=/meety/v3/staging
TAGS='[{"Key":"Service","Value":"meety"},{"Key":"Project","Value":"meety"},{"Key":"Version","Value":"v3"},{"Key":"Env","Value":"staging"},{"Key":"ManagedBy","Value":"script"}]'

# 넣을 목록: <V3 이름> <종류> <출처>
#   copy:<V2 이름>  V2 staging 값을 그대로 복사한다(같은 카카오 앱)
#   fixed:<값>      정해진 값을 넣는다. 공개 저장소의 MySQL 정의(envs/staging/data/mysql.yaml)에도 적히는 이름이다
#   random:<길이>   영문 대소문자와 숫자로 새로 만든다(MySQL, Redis, JWT 모두 따옴표 문제 없음)
# DB, Redis 비밀번호와 JWT 키는 V2와 다르게 새로 만든다. V3 staging은 DB, Redis를 새로 띄우는 별개 환경이다.
# DB 이름과 계정 이름은 V3 전용 이름을 쓴다. 오퍼레이터가 이름을 Git 파일에서 읽어 공개되므로 V2 이름을 쓰지 않는다.
# JWT_SECRET은 BE가 UTF-8 바이트를 그대로 HMAC 키로 쓰므로(Keys.hmacShaKeyFor) 32바이트 이상이어야 한다.
# RabbitMQ 접속 정보는 MQ 운영 위치를 정한 뒤 추가한다.
ITEMS="
db/DB_NAME            String       fixed:meety
db/DB_USER            String       fixed:meety_app
db/DB_PASSWORD        SecureString random:32
db/DB_READ_USER       SecureString fixed:meety_read
db/DB_READ_PASSWORD   SecureString random:32
db/REDIS_PASSWORD     SecureString random:32
be/JWT_SECRET         SecureString random:64
be/KAKAO_CLIENT_ID    SecureString copy:be/KAKAO_CLIENT_ID
be/KAKAO_CLIENT_SECRET SecureString copy:be/KAKAO_CLIENT_SECRET
be/KAKAO_ADMIN_KEY    SecureString copy:be/KAKAO_ADMIN_KEY
be/INTERNAL_API_KEY   SecureString copy:be/INTERNAL_API_KEY
"

random_value() { # <길이>
  local v=""
  while [ ${#v} -lt "$1" ]; do
    v+=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
  done
  printf '%s' "${v:0:$1}"
}

exists() { # <이름>
  aws ssm get-parameter --name "$1" --query Parameter.Name --output text >/dev/null 2>&1
}

umask 077
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

created=0 skipped=0
while read -r name type source; do
  [ -z "$name" ] && continue
  target="$V3/$name"
  if exists "$target"; then
    echo "건너뜀(이미 있음): $target"
    skipped=$((skipped + 1))
    continue
  fi
  if $DRY_RUN; then
    echo "넣을 예정: $target ($type, ${source/copy:/V2 $V2/})"
    continue
  fi

  case "$source" in
    copy:*) value=$(aws ssm get-parameter --name "$V2/${source#copy:}" --with-decryption --query Parameter.Value --output text) ;;
    random:*) value=$(random_value "${source#random:}") ;;
    fixed:*) value=${source#fixed:} ;;
  esac
  [ -n "$value" ] || { echo "값이 비어 있습니다: $target ($source)"; exit 1; }

  # 값이 명령줄(ps)에 보이지 않도록 본인만 읽을 수 있는 임시 파일(600)로 넘기고 바로 지운다
  # (printf는 셸 내장이라 프로세스 인자에 남지 않는다. AWS CLI는 file:///dev/stdin을 읽지 못했다)
  printf '%s' "$value" |
    python3 -c 'import json,sys; print(json.dumps({"Name":sys.argv[1],"Type":sys.argv[2],"Value":sys.stdin.read(),"Tags":json.loads(sys.argv[3])}))' \
      "$target" "$type" "$TAGS" >"$TMP"
  aws ssm put-parameter --cli-input-json "file://$TMP" --query Version --output text >/dev/null
  : >"$TMP"
  unset value
  echo "넣음: $target ($type, ${source%%:*})"
  created=$((created + 1))
done <<<"$ITEMS"

$DRY_RUN && echo "[dry-run] 아무것도 쓰지 않았습니다" || echo "[결과] 넣음 $created, 건너뜀 $skipped"
