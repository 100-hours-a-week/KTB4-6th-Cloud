# 앱 이미지 저장소와 앱 CI의 push 전용 역할 (5단계 8번 배포 설계 4.1절, 4.5절)
# - 저장소 이름은 meety/{앱}이다. 3단계는 BE만 만들고 FE, AI, 앱 Helm 차트는 4단계에서 더한다.
# - 노드는 노드 역할(AmazonEC2ContainerRegistryReadOnly)로 이미지를 받는다. 따로 권한을 주지 않는다.

resource "aws_ecr_repository" "be" {
  name = "${var.project}/be"

  # 같은 태그를 다른 이미지로 덮어쓰지 못하게 한다. 배포는 태그가 아니라 digest로 고정한다.
  image_tag_mutability = "IMMUTABLE"

  # push할 때 기본 취약점 검사를 한다 (무료)
  image_scanning_configuration {
    scan_on_push = true
  }

  tags = {
    Name = "${var.project}/be"
  }
}

# 오래된 이미지 정리 규칙은 아직 두지 않는다.
# 멀티 아키텍처 이미지는 아키텍처별 이미지가 태그 없이 묶여 있어, "태그 없는 이미지 삭제" 규칙이 이를 지울 수 있다.
# 정리 방식은 이미지가 쌓인 뒤 4단계에서 정한다.

# BE 저장소 CI가 meety/be에 push할 때 쓰는 역할. 지정한 브랜치의 실행에서만 쓸 수 있다.
resource "aws_iam_role" "gha_ecr_push_be" {
  name = "${local.name_prefix}-gha-ecr-push-be"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = data.aws_iam_openid_connect_provider.github.arn }
      Action    = ["sts:AssumeRoleWithWebIdentity", "sts:TagSession"]
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = var.gha_ecr_push_be_subjects
        }
      }
    }]
  })

  tags = {
    Name = "${local.name_prefix}-gha-ecr-push-be"
  }
}

resource "aws_iam_role_policy" "gha_ecr_push_be" {
  name = "push-meety-be"
  role = aws_iam_role.gha_ecr_push_be.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # 로그인 토큰은 저장소를 지정할 수 없는 API다
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = "*"
      },
      {
        # push와, 아키텍처별 이미지를 하나로 묶을 때(imagetools create) 필요한 읽기만 준다. 삭제 권한은 없다.
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
        ]
        Resource = aws_ecr_repository.be.arn
      },
    ]
  })
}
