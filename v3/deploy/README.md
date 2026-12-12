# V3 배포 설정

Argo CD가 클러스터에 반영하는 매니페스트를 둔다(5단계 8번 배포 설계 3장). Argo CD는 `main` 브랜치의 이 폴더만 본다.

| 폴더 | 내용 | 리뷰 |
| --- | --- | --- |
| `charts/` | 우리 앱 공통 Helm 차트 `meety-app` | 담당 팀 + Cloud |
| `envs/staging/` | `staging` 워크로드별 값 파일 | 검사만 통과하면 자동 머지 |
| `envs/staging/data/` | `staging` 데이터 저장소(MySQL, Redis)와 비밀번호 ExternalSecret | Cloud |
| `envs/prod/` | `prod` 워크로드별 값 파일 | 담당 팀 |
| `platform/` | Argo CD, LBC, Karpenter, KEDA, ESO 등 외부 애드온 값 파일, Namespace, NodePool | Cloud |

- 비밀값은 여기에 두지 않는다. Parameter Store에 두고 External Secrets Operator로 가져온다(5단계 9번 보안과 격리 설계 6장).
- 폴더 이름은 구축하면서 바뀔 수 있다. 바뀌면 이 표와 `.github/CODEOWNERS`를 함께 고친다.

## `platform/` 구성 (5단계 8번 7장)

| 경로 | 내용 |
| --- | --- |
| `bootstrap/root.yaml` | 루트 Application. 부트스트랩 스크립트가 처음 한 번 등록한다 |
| `apps/` | 루트가 읽는 Application과 AppProject. 파일 하나가 Application 하나다(app-of-apps) |
| `values/` | 외부 Helm 차트의 값 파일. 파일 이름이 Application 이름과 같다 |
| `namespaces/` | 환경 Namespace, LimitRange, PriorityClass |
| `nodepools/` | Karpenter EC2NodeClass와 NodePool |
| `storage/` | StorageClass `gp3`(데이터 저장소의 EBS 볼륨) |
| `secretstores/` | 환경 Namespace의 SecretStore. ESO가 환경별 역할로 Parameter Store를 읽는다 |

반영 순서는 `argocd.argoproj.io/sync-wave`로 지킨다: -1 AppProject → 0 Argo CD → 1 Namespace, cert-manager(LBC 웹훅 인증서), StorageClass(storage) → 2 컨트롤러(LBC, Karpenter, KEDA, metrics-server, ESO, MySQL 오퍼레이터) → 3 NodePool, 환경별 SecretStore(secretstores) → 4 데이터 저장소(staging-data) → 5 서비스(staging-be-api, 공통 차트 `charts/meety-app`과 `envs/staging/<워크로드>.yaml`).

- 처음 설치와 복구: `v3/scripts/argocd-bootstrap.sh [브랜치]`
- 화면 접속(임시, 포트 포워딩): `v3/scripts/argocd-ui.sh`, 처음 비밀번호는 `v3/scripts/argocd-ui.sh password`
- Terraform 이름(클러스터, VPC ID, SQS 큐, 노드 역할)이 `values/`와 `nodepools/`에 적혀 있다. Terraform에서 바꾸면 함께 고친다(8번 7.3절).
