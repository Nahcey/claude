# sikchung 운영 스크립트 공통 라이브러리 (source 전용, 직접 실행 X)
# 모든 스크립트 첫 줄: source "$(dirname "$0")/_lib.sh"

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
STACK_NAME="${STACK_NAME:-sikchung}"

require_cli() {
  local missing=0
  for cmd in aws jq curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "필수 명령어 누락: $cmd" >&2
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] || exit 1
}

# AWS 자격증명 사전 점검. 실패 시 aws 원문 오류 + 원인별 안내 출력 후 종료.
# (sts get-caller-identity 는 IAM 권한 없이도 호출 가능 → 순수 자격증명 검사)
# 참고: 배포(GitHub Actions)는 OIDC 라 키가 없지만, 이 운영 스크립트는
#       실행하는 기기의 자격증명을 쓴다. README "0-A. 자격증명" 참고.
check_aws_auth() {
  local err
  if err=$(aws sts get-caller-identity --region "$AWS_REGION" --output text 2>&1 >/dev/null); then
    return 0
  fi
  echo "AWS 자격증명 확인 실패:" >&2
  printf '  %s\n' "$err" >&2
  case "$err" in
    *InvalidClientTokenId*|*SignatureDoesNotMatch*|*"security token included in the request is invalid"*)
      echo "→ 저장된 액세스 키가 무효 (삭제·비활성화·오타). IAM 에서 운영용 키 재발급 후 aws configure," >&2
      echo "  또는 AWS CloudShell 에서 실행. (README '0-A. 자격증명' 참고)" >&2 ;;
    *ExpiredToken*)
      echo "→ 임시 자격증명 만료. 다시 발급받을 것." >&2 ;;
    *"Unable to locate credentials"*)
      echo "→ 자격증명 미설정. aws configure 실행, 또는 AWS CloudShell 에서 실행." >&2 ;;
    *"Could not connect"*|*"Connect timeout"*|*EndpointConnectionError*)
      echo "→ 네트워크 연결 문제. 인터넷 연결 확인." >&2 ;;
  esac
  exit 1
}

# CloudFormation Output 값 한 개 조회
_describe_output() {
  aws cloudformation describe-stacks \
    --stack-name "$STACK_NAME" \
    --region "$AWS_REGION" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" \
    --output text
}

get_output() {
  local key="$1"
  local val err
  # 성공 시 stderr 는 버림 (awscli 경고가 값에 섞이지 않도록)
  if ! val=$(_describe_output "$key" 2>/dev/null); then
    # 실패 시에만 재호출해 aws 원문 오류를 보여준다
    err=$(_describe_output "$key" 2>&1 >/dev/null || true)
    echo "스택 '$STACK_NAME' ($AWS_REGION) 조회 실패:" >&2
    printf '  %s\n' "${err:-(오류 메시지 없음)}" >&2
    case "$err" in
      *"does not exist"*)
        echo "→ 스택 이름/리전 확인. 다른 이름이면: STACK_NAME=<이름> bash scripts/..." >&2 ;;
      *AccessDenied*|*"not authorized"*)
        echo "→ 이 자격증명에 cloudformation:DescribeStacks 권한 없음 (README '0-A. 자격증명' 정책 참고)" >&2 ;;
    esac
    exit 1
  fi
  if [ -z "$val" ] || [ "$val" = "None" ]; then
    echo "스택 출력값 없음: $key (스택 '$STACK_NAME' 은 있으나 해당 Output 미정의 — infra/template.yaml Outputs 확인)" >&2
    exit 1
  fi
  printf '%s' "$val"
}

# 자주 쓰는 출력값을 환경변수로 한 번에 로드
load_outputs() {
  require_cli
  check_aws_auth
  USER_POOL_ID="$(get_output UserPoolId)"
  CLIENT_ID="$(get_output ClientId)"
  TABLE_NAME="$(get_output TableName)"
  COGNITO_DOMAIN="$(get_output CognitoDomain)"
  API_ENDPOINT="$(get_output ApiEndpoint)"
  CF_DOMAIN="$(get_output CloudFrontDomain 2>/dev/null || true)"
  export USER_POOL_ID CLIENT_ID TABLE_NAME COGNITO_DOMAIN API_ENDPOINT CF_DOMAIN
}

# 비밀번호 정책 검증: 8자+, 대소문자+숫자+특수문자
validate_password() {
  local pw="$1"
  [ "${#pw}" -ge 8 ] || { echo "비밀번호 8자 이상" >&2; return 1; }
  [[ "$pw" =~ [A-Z] ]]      || { echo "대문자 포함 필요"   >&2; return 1; }
  [[ "$pw" =~ [a-z] ]]      || { echo "소문자 포함 필요"   >&2; return 1; }
  [[ "$pw" =~ [0-9] ]]      || { echo "숫자 포함 필요"     >&2; return 1; }
  [[ "$pw" =~ [^A-Za-z0-9] ]] || { echo "특수문자 포함 필요" >&2; return 1; }
  return 0
}

# Cognito 사용자의 sub 조회 (인자: username)
get_user_sub() {
  local username="$1"
  aws cognito-idp admin-get-user \
    --user-pool-id "$USER_POOL_ID" \
    --region "$AWS_REGION" \
    --username "$username" \
    --query "UserAttributes[?Name=='sub'].Value" \
    --output text 2>/dev/null || true
}

# 사용자 존재 여부 (0=존재, 1=없음)
user_exists() {
  local username="$1"
  aws cognito-idp admin-get-user \
    --user-pool-id "$USER_POOL_ID" \
    --region "$AWS_REGION" \
    --username "$username" \
    >/dev/null 2>&1
}

# MEMBER DynamoDB 레코드 생성 (default 값). 인자: sub username name [group]
# group: A~E 중 하나 또는 빈 문자열(미지정)
put_member_default() {
  local sub="$1"
  local username="$2"
  local name="$3"
  local group="${4:-}"
  local ts
  ts="$(date -u +%FT%TZ)"
  local item
  item=$(jq -n \
    --arg sub      "$sub"      \
    --arg username "$username" \
    --arg name     "$name"     \
    --arg ts       "$ts"       \
    --arg group    "$group"    \
    '{ PK: {S: "MEMBER"}, SK: {S: $sub},
       username:   {S: $username},
       name:       {S: $name},
       restricted: {L: [{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false},{BOOL:false}]},
       double:     {BOOL: false},
       rookie:     {BOOL: false},
       excluded:   {BOOL: false},
       priority:   {N: "0"},
       updatedAt:  {S: $ts}
     }
     | if $group != "" then . + {group: {S: $group}} else . end')
  aws dynamodb put-item \
    --table-name "$TABLE_NAME" \
    --region "$AWS_REGION" \
    --item "$item" >/dev/null
}

# Cognito 사용자 1명 생성 + 그룹 추가 + MEMBER 레코드. 인자: username name role tempPw [group]
# group: A~E 중 하나 또는 빈 문자열(미지정). 반환: 0=생성, 2=이미 존재(스킵)
create_cognito_user() {
  local username="$1" name="$2" role="$3" temp_pw="$4" group="${5:-}"
  if user_exists "$username"; then
    return 2
  fi
  local resp sub
  resp=$(aws cognito-idp admin-create-user \
    --user-pool-id "$USER_POOL_ID" \
    --region "$AWS_REGION" \
    --username "$username" \
    --user-attributes Name=custom:displayName,Value="$name" \
    --temporary-password "$temp_pw" \
    --message-action SUPPRESS \
    --output json)
  sub=$(echo "$resp" | jq -r '.User.Attributes[] | select(.Name=="sub") | .Value')
  [ -n "$sub" ] && [ "$sub" != "null" ] || { echo "sub 조회 실패: $username" >&2; return 1; }

  # 임시비번 유효기간은 UserPool의 UnusedAccountValidityDays(90일)로 관리됨 (template.yaml)

  aws cognito-idp admin-add-user-to-group \
    --user-pool-id "$USER_POOL_ID" \
    --region "$AWS_REGION" \
    --username "$username" \
    --group-name "$role" >/dev/null

  put_member_default "$sub" "$username" "$name" "$group"
  return 0
}
