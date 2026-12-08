# 식당 청소 일정 생성기 — AWS 백엔드 + CloudFront 호스팅

분대 청소 일정 자동 생성 앱. 모바일 우선, 역할 기반 권한 (admin / leader / member).
Termux 에서 `git push` 만으로 전체 배포가 끝나도록 구성됨.

```
Termux (git push)
  → GitHub Actions (sam build/deploy → s3 sync → cloudfront invalidate)
    → AWS: Cognito + API GW + Lambda + DynamoDB + S3 + CloudFront
    → 접속: https://<cloudfront_domain>
```

---

## 0. 환경 준비 (Termux)

이미 설치되어 있다면 스킵. 새 기기에서는:

```bash
pkg update && pkg upgrade -y
pkg install -y nodejs git curl jq python
pip install awscli
```

> Termux 는 `git push` + 운영 스크립트만 실행함. `sam` / `cdk` / `docker` 는 필요 없음.

---

## 0-A. 자격증명 — 배포와 운영 스크립트는 따로

| 용도 | 실행 위치 | 자격증명 |
|------|----------|----------|
| 배포 (sam deploy · s3 sync · CloudFront 무효화) | GitHub Actions | **OIDC** — IAM role `sikchung-gha-deploy` 의 임시 자격증명. 저장된 키 없음 |
| 운영 스크립트 (`scripts/*.sh`) | AWS CloudShell 또는 Termux | 스크립트를 **실행하는 기기의** 자격증명 |

> OIDC 는 GitHub 이 Actions 러너에 발급한 토큰으로 role 을 맡는 방식이라 **러너 안에서만** 동작한다.
> Termux(휴대폰)에는 그런 토큰 발급자가 없으므로, 운영 스크립트는 OIDC 를 쓸 수 없고 별도 자격증명이 필요하다.
> "키 없이" 는 **GitHub 에 키를 저장하지 않는다**는 뜻이다.

### 배포용 OIDC 설정 (최초 1회)

1. IAM 관리 권한이 있는 환경(AWS CloudShell 권장)에서 부트스트랩 실행:
   ```bash
   bash sikchung/scripts/bootstrap-oidc.sh
   ```
   OIDC provider · role `sikchung-gha-deploy` · 배포 권한 정책을 만들고(멱등) 마지막에 role ARN 을 출력한다.
2. GitHub 저장소 Settings → Secrets and variables → Actions → **Variables** 탭:

   | Variable 이름 | 값 |
   |---------------|----|
   | `AWS_DEPLOY_ROLE_ARN` | 1번에서 출력된 role ARN |

3. role 의 trust 는 `repo:Nahcey/claude:ref:refs/heads/main` 으로 고정 → **main 브랜치에서 돈 워크플로만** role 을 맡을 수 있다 (PR·다른 브랜치 불가).
4. 예전 방식의 `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` **Secrets 는 더 이상 쓰지 않는다**. 남아 있다면 Secrets 에서 삭제하고, 해당 IAM 액세스 키도 비활성화·삭제.

### 운영 스크립트용 자격증명

**방법 1 — AWS CloudShell (권장, 저장 키 없음)**

AWS 콘솔(서울 리전) 상단 `>_` 아이콘. 콘솔 로그인 권한을 그대로 쓰므로 액세스 키가 필요 없다.
AWS CLI v2 · jq · git 이 기본 설치되어 있고, 홈 디렉터리는 세션이 끝나도 유지된다.

```bash
# 최초 1회
git clone https://github.com/Nahcey/claude.git
# 이후
cd ~/claude && git pull
cd sikchung && bash scripts/list-users.sh
```

> 스크립트 첫 줄(shebang)이 Termux 경로라 `./scripts/xxx.sh` 로는 안 돈다. 반드시 `bash scripts/xxx.sh` 로 실행.

**방법 2 — Termux + 운영 전용 IAM 사용자 (최소 권한)**

휴대폰에 장기 키를 둬야 하므로 **관리자(AdministratorAccess) 키는 두지 않는다.**
운영 전용 IAM 사용자(예: `sikchung-ops`)를 만들어 아래 정책만 붙이고, 그 키로 `aws configure`
(region `ap-northeast-2`, output `json`). `<ACCOUNT_ID>` 는 12자리 계정 번호로 치환.

조회만 할 거면(`list-users.sh`) `StackOutputs` · `CognitoRead` · `DynamoRead` 세 블록만 붙이면 된다.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Sid": "StackOutputs", "Effect": "Allow",
      "Action": "cloudformation:DescribeStacks",
      "Resource": "arn:aws:cloudformation:ap-northeast-2:<ACCOUNT_ID>:stack/sikchung/*" },
    { "Sid": "CognitoRead", "Effect": "Allow",
      "Action": ["cognito-idp:ListUsers", "cognito-idp:ListUsersInGroup",
                 "cognito-idp:AdminGetUser", "cognito-idp:AdminListGroupsForUser"],
      "Resource": "arn:aws:cognito-idp:ap-northeast-2:<ACCOUNT_ID>:userpool/*" },
    { "Sid": "CognitoWrite", "Effect": "Allow",
      "Action": ["cognito-idp:AdminCreateUser", "cognito-idp:AdminDeleteUser",
                 "cognito-idp:AdminAddUserToGroup", "cognito-idp:AdminRemoveUserFromGroup",
                 "cognito-idp:AdminSetUserPassword"],
      "Resource": "arn:aws:cognito-idp:ap-northeast-2:<ACCOUNT_ID>:userpool/*" },
    { "Sid": "DynamoRead", "Effect": "Allow",
      "Action": ["dynamodb:Query", "dynamodb:GetItem", "dynamodb:DescribeTable"],
      "Resource": "arn:aws:dynamodb:ap-northeast-2:<ACCOUNT_ID>:table/SikchungData" },
    { "Sid": "DynamoWrite", "Effect": "Allow",
      "Action": ["dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"],
      "Resource": "arn:aws:dynamodb:ap-northeast-2:<ACCOUNT_ID>:table/SikchungData" },
    { "Sid": "LogsList", "Effect": "Allow",
      "Action": "logs:DescribeLogGroups", "Resource": "*" },
    { "Sid": "LogsRead", "Effect": "Allow",
      "Action": ["logs:FilterLogEvents", "logs:GetLogEvents", "logs:StartLiveTail"],
      "Resource": "arn:aws:logs:ap-northeast-2:<ACCOUNT_ID>:log-group:/aws/lambda/sikchung-*" }
  ]
}
```

> `bootstrap-oidc.sh` 는 IAM role 을 만드는 스크립트라 이 정책으로는 실행 불가 — CloudShell(방법 1)에서 실행.

자격증명 문제가 있으면 스크립트가 시작 시 `aws sts get-caller-identity` 로 점검해 **AWS 원문 오류와 원인별 안내**를 출력하고 멈춘다 (아래 트러블슈팅 표 참고).

---

## 1. 최초 배포

```bash
git push origin main   # 또는 PR 머지
```

GitHub → Actions 탭의 **"Deploy Sikchung Backend (OIDC + single ECR repo)"** 워크플로우 진행 확인.
(`sikchung/backend` · `infra` · `frontend` 또는 워크플로우 파일이 바뀐 push 에서만 자동 실행. 그 외엔 Actions 탭에서 수동 실행(workflow_dispatch).)

**예상 소요 시간**
- SAM build/deploy: 3~5 분
- CloudFront 최초 전파: **10~20 분**
- 전체: **15~25 분**

워크플로우 종료 후 Job Summary 에 다음이 출력됨:
- **URL**: `https://<cloudfront_domain>`
- 스택 출력값 표 (UserPoolId / ClientId / ApiEndpoint 등)

---

## 2. 로그인 방식 — 아이디(username) 기반

이메일이 아닌 **아이디(username)** 로 로그인한다. 분대원의 아이디-이름은
생성 시점에 `custom:displayName` 으로 고정 입력된다 (로그인 후 이름 선택 불필요).

### 아이디-이름 매핑 (고정)

| 아이디         | 이름   | 권한    |  | 아이디         | 이름   | 권한    |
|----------------|--------|---------|--|----------------|--------|---------|
| wjdqhwndeo00   | 박예찬 | admin   |  | wjdqhwndeo07   | 정한결 | member  |
| wjdqhwndeo01   | 이동민 | member  |  | wjdqhwndeo08   | 김최원 | member  |
| wjdqhwndeo02   | 김기환 | member  |  | wjdqhwndeo09   | 오승호 | member  |
| wjdqhwndeo03   | 정우진 | member  |  | wjdqhwndeo11   | 권기범 | member  |
| wjdqhwndeo04   | 윤민형 | member  |  | wjdqhwndeo12   | 최정협 | member  |
| wjdqhwndeo05   | 한우현 | member  |  | wjdqhwndeo13   | 전유찬 | member  |
| wjdqhwndeo06   | 권정훈 | member  |  | _(wjdqhwndeo10 없음)_ |  |  |

> **wjdqhwndeo10 은 존재하지 않음.** 박예찬은 admin 으로 `wjdqhwndeo00` 에 별도 생성되며,
> 박예찬도 청소 당번 인원 카드를 가진다 (분대장 2명은 아래 set-role 로 지정).

> ⚠️ **User Pool 재생성 주의** — 이번 변경(이메일→아이디 로그인)은 Cognito
> User Pool 의 `UsernameAttributes` 변경이라 CloudFormation 이 **User Pool 을
> 교체(replace)** 한다. 결과적으로:
> - UserPoolId / ClientId 가 새로 발급됨 (config.js·콜백 URL 은 워크플로우가 자동 갱신)
> - **기존 모든 계정(admin 포함)이 삭제됨** → 배포 후 admin + 분대원 **재생성 필요**

---

## 3. 배포 후 운영 순서 (최초 1회)

```bash
# 1) Actions 통과 + 스택 UPDATE_COMPLETE 확인 후

# 2) admin(박예찬) 생성
bash sikchung/scripts/create-admin.sh wjdqhwndeo00 TempPass123! "박예찬"

# 3) 분대원 12명 일괄 생성 (전원 member)
bash sikchung/scripts/batch-create-members.sh TempPass123!

# 4) 분대장 2명 지정 (예: 김기환·한우현)
bash sikchung/scripts/set-role.sh wjdqhwndeo02 leader
bash sikchung/scripts/set-role.sh wjdqhwndeo05 leader

# 5) 분대원에게 "아이디 wjdqhwndeoNN / 임시비번 TempPass123!" 배포
# 6) 각자 첫 로그인 시 새 비밀번호 설정 (Cognito 기본 동작)
```

---

## 4. 일상 운영 명령

```bash
# 분대원 단건 추가 (배치에서 누락된 경우 등)
bash sikchung/scripts/create-user.sh wjdqhwndeo01 member "이동민" TempPass123!

# 권한 부여 (분대장 지정)
bash sikchung/scripts/set-role.sh wjdqhwndeo02 leader

# 권한 회수 (분대원으로 되돌리기)
bash sikchung/scripts/set-role.sh wjdqhwndeo02 member

# 비밀번호 리셋 (분실 시 admin 이 강제 설정 — 즉시 영구 적용)
bash sikchung/scripts/reset-password.sh wjdqhwndeo05 NewPass123!

# 사용자 삭제 (확인 프롬프트 있음)
bash sikchung/scripts/delete-user.sh wjdqhwndeo05

# 사용자 목록 (그룹별 + 무소속, 아이디/이름/sub 표시)
bash sikchung/scripts/list-users.sh

# Lambda 로그 (인자 없으면 함수 목록 출력)
bash sikchung/scripts/logs.sh
bash sikchung/scripts/logs.sh MeFunction

# 배포 헬스체크
bash sikchung/scripts/check-deployment.sh

# 코드 변경 시
git push        # → Actions 가 자동 재배포 + CloudFront 무효화
```

> 권한 변경(set-role) 후 해당 사용자는 **다음 로그인부터** 새 권한 토큰을 받는다.

---

## 4. 권한 구조

| 역할   | 인원 | 가능한 작업                              |
|--------|------|------------------------------------------|
| admin  | 1명  | 전체 권한 · 사용자 생성/삭제/역할 변경    |
| leader | 2명  | 전체 인원 조회/수정 · 주간 일정 생성/저장 |
| member | 다수 | 본인 정보 조회/수정 · 최신 일정 조회      |

JWT 의 `cognito:groups` 클레임으로 판정. 백엔드(`lib/auth.js`) 와 프론트엔드(`permissions.js`) 양쪽에서 검증.

---

## 5. DynamoDB 스키마 (`SikchungData`, PAY_PER_REQUEST)

| PK       | SK            | 속성                                                        |
|----------|---------------|-------------------------------------------------------------|
| MEMBER   | `{cognito_sub}` | username, name(한글), restricted[12], double, rookie, priority, updatedAt |
| SCHEDULE | `{yyyy-ww}`     | scheduleData(JSON), generatedBy, generatedByEmail, generatedAt   |

> `name` 은 생성 시 박은 한글 이름(`custom:displayName`). `username` 은
> Cognito 아이디(wjdqhwndeoNN) 로, 삭제·권한변경 시 Cognito 조회에 사용.

---

## 6. 프로젝트 구조

```
sikchung/
├── frontend/
│   ├── index3.html          메인 앱 (백엔드 연동 완료)
│   ├── auth.js              Cognito Hosted UI OAuth2 로그인 흐름
│   ├── api.js               백엔드 API 클라이언트
│   ├── permissions.js       JWT 디코딩 + 역할 확인
│   ├── config.example.js    런타임 설정 예시
│   └── config.js            실제 값 (gitignore · Actions 가 자동 생성)
├── backend/
│   ├── handlers/  me / members / schedule / admin / postConfirmation
│   ├── lib/       auth · db · response
│   └── package.json
├── infra/
│   ├── template.yaml        SAM 템플릿 (Cognito · API GW · Lambda · DDB · S3 · CloudFront)
│   └── samconfig.toml
├── scripts/                 운영 스크립트 (Termux / CloudShell, "0-A. 자격증명" 참고)
│   ├── _lib.sh                    공통 라이브러리 (source 전용, 자격증명 사전 점검 포함)
│   ├── bootstrap-oidc.sh          배포용 OIDC provider + role 생성 (최초 1회, IAM 권한 필요)
│   ├── create-admin.sh            admin 생성 (username 기반)
│   ├── batch-create-members.sh    분대원 12명 일괄 생성
│   ├── create-user.sh             단건 사용자 생성
│   ├── set-role.sh                권한 부여/회수 (admin/leader/member)
│   ├── set-group.sh               라인(그룹 A~E) 변경
│   ├── promote.sh                 기수 승급 (빈 라인 발생 시 아래 라인 한 칸씩 위로)
│   ├── migrate-groups.sh          라인 일괄 설정 (일회성 마이그레이션 — 덮어씀)
│   ├── set-schedule-mode.sh       일정 모드(normal|summer) 조회/변경
│   ├── reset-password.sh          비밀번호 강제 재설정
│   ├── batch-reissue-temppass.sh  임시 비번 일괄 재발급
│   ├── batch-reset-expired.sh     임시 비번 만료 계정 일괄 복구
│   ├── delete-user.sh             사용자 삭제
│   ├── list-users.sh              권한별+무소속 목록 (아이디/이름/라인/sub)
│   ├── logs.sh                    Lambda 로그 tail
│   └── check-deployment.sh        배포 헬스체크
└── README.md
.github/workflows/
├── deploy-backend.yml        CI/CD (OIDC, 단일 ECR repo)
└── cleanup-ecr.yml           옛 함수별 ECR repo 1개 수동 삭제 (workflow_dispatch)
```

---

## 7. 트러블슈팅 (Termux 특화)

| 증상 | 진단/해결 |
|------|----------|
| GitHub Actions 실패 | Actions 탭에서 실패 단계 로그 확인. SAM build 실패 시 `template.yaml` 문법 점검. |
| CloudFront 가 새 코드를 안 보여줌 | 캐시 무효화 대기 5~10 분. 브라우저 시크릿 모드로 재접속. |
| CORS 에러 | URL 끝에 `?debug=1` 붙여서 Eruda 콘솔 → Network 탭 확인. `OPTIONS` 응답 상태 점검. |
| Cognito `redirect_mismatch` | Actions 의 **Update Cognito callback URLs** 단계 재실행 (workflow_dispatch). |
| Lambda 에러 | `bash scripts/logs.sh <함수명>` 으로 실시간 로그 확인. |
| 임시 비밀번호 거부 | Cognito 정책 8자+ · 대소문자+숫자+특수문자 미충족. |
| 401 만 반복 | 토큰 만료 (auth.js 가 자동 재발급 시도하지만 refresh 도 만료된 경우 재로그인 필요). |
| `aws` 명령 not found | `pip install awscli`. 자격증명은 "0-A. 자격증명" 참고. |
| `AWS 자격증명 확인 실패` + `InvalidClientTokenId` / `security token ... invalid` | Termux 에 저장된 키가 무효(삭제·비활성화). CloudShell 에서 실행하거나, 운영 전용 IAM 사용자 키 재발급 후 `aws configure`. |
| `AWS 자격증명 확인 실패` + `Unable to locate credentials` | 자격증명 미설정. 위와 동일. |
| `스택 'sikchung' ... 조회 실패` + `does not exist` | 스택 이름/리전 불일치. `STACK_NAME=<이름> bash scripts/...` |
| `스택 'sikchung' ... 조회 실패` + `AccessDenied` | 해당 자격증명에 권한 부족. "0-A" 의 운영 정책 확인. |
| `logs.sh` 에서 `Invalid choice: 'tail'` | `aws logs tail` 은 AWS CLI v2 명령. pip 로 설치한 v1 이면 CloudShell 에서 실행. |
| Actions 의 Configure AWS credentials 단계 실패 | repo Variable `AWS_DEPLOY_ROLE_ARN` 확인, main 브랜치에서 실행했는지 확인 (trust 가 main 고정). |

---

## 8. 비용 추정 (분대 ~15 명, 월간)

| 서비스 | 사용량 | 비용 |
|--------|-------|------|
| Cognito MAU | <50 | 무료 (월 10,000명까지) |
| Lambda 호출 | ~수천 | 무료 (월 1M까지) |
| API Gateway HTTP API | ~수천 | 무료 (월 1M까지) |
| DynamoDB on-demand | 매우 적음 | < $0.10 |
| S3 | 정적 자원 ~1MB | < $0.01 |
| CloudFront | < 1GB/월 | 무료 등급 |
| **합계** | | **$0 ~ $1** |

---

## 9. 모바일 디버깅

브라우저 URL 끝에 `?debug=1` 추가 → Eruda 콘솔이 우측 하단에 표시됨.

```
https://<cloudfront_domain>/?debug=1
```

---

## 10. 동작 확인 체크리스트

배포 후 다음을 순서대로 확인:

- [ ] GitHub Actions 녹색 ✓ 완료, 스택 UPDATE_COMPLETE
- [ ] Actions Job Summary 에 CloudFront URL 표시
- [ ] `curl -I https://<cloudfront_domain>/` → `HTTP/2 200`
- [ ] `bash scripts/check-deployment.sh` 가 모든 항목 ✓
- [ ] User Pool 이 **아이디(username) 로그인**으로 재생성됨 (이메일 입력란 없음)
- [ ] `create-admin.sh wjdqhwndeo00 ... "박예찬"` + `batch-create-members.sh` 로 13명 생성
- [ ] `list-users.sh` 가 admin 1 · member 12 · 각자 한글 이름 표시
- [ ] 모바일 Chrome 접속 시 Cognito 로그인 화면이 **"사용자 이름"** 입력을 받음
- [ ] 아이디 `wjdqhwndeo00` + 임시비번 로그인 → 새 비번 설정 화면 자동 표시
- [ ] 새 비번 설정 후 admin/leader UI (전체 인원 카드 + "일정 생성" 버튼) 노출
- [ ] `set-role.sh wjdqhwndeo02 leader` 후 해당 계정 재로그인 → leader UI 노출
- [ ] 분대원 계정으로 로그인 → 본인 한글 이름 "내 설정" 카드 + 최신 일정만 표시
- [ ] member 가 다른 인원 카드를 볼 수 없음
- [ ] leader 가 "일정 생성" → "확정 저장" → 모든 계정에서 동일 일정 조회
- [ ] `?debug=1` 으로 Eruda 콘솔 표시

---

## 11. 알려진 제약 / 후속 작업

- **커스텀 도메인 미지원**: CloudFront 기본 `*.cloudfront.net` 도메인만 사용. 추후 ACM + Route53 추가 시 별도 작업 필요.
- **API CORS 가 `*`**: 운영 환경에서는 CloudFront 도메인으로 제한 권장 (`template.yaml` 의 `CorsConfiguration.AllowOrigins`).
- **localhost 콜백 URL**: Stage 4 의 localhost 콜백은 deploy 시 CloudFront URL 로 **덮어쓰기됨**. 로컬 개발 재개 시 `aws cognito-idp update-user-pool-client` 로 `http://localhost:8080/index3.html` 을 추가 필요.
- **Cognito 사용자 수 증가**: MAU 10,000 초과 시 유료. 분대 단위에선 무관.
- **PostConfirmation 트리거**: 스크립트로 생성된 사용자는 트리거가 거의 발화하지 않음. 스크립트(`_lib.sh` 의 `create_cognito_user`)가 DynamoDB MEMBER 레코드를 직접 생성하여 안전.
- **이메일 미사용**: 아이디 기반 로그인이라 이메일 검증·비밀번호 자동복구(forgot password) 미지원. 비번 분실 시 admin 이 `reset-password.sh` 로 처리.
- **권한 변경 반영 시점**: `set-role.sh` 후 기존 발급된 토큰에는 옛 권한이 남아있음 → 해당 사용자가 재로그인(또는 토큰 만료)해야 새 권한 적용.
