# ESO 환경별 읽기 역할 (5단계 9번 보안과 격리 설계 6.2절)
# - ESO 컨트롤러 역할(meety-v3-eso-controller, pod_identity.tf)만 넘겨받을(assume) 수 있다.
# - staging Namespace의 SecretStore가 이 역할을 지정한다. 다른 환경의 경로는 읽지 못한다.
# - 경로는 V2 staging(/meety/staging)과 나눈 /meety/v3/staging 이다. V3 staging은 DB, Redis, JWT 키를 새로 쓰는 별개 환경이라서다(구축 때 결정, 설계 6.1절은 V2 경로 그대로).

locals {
  eso_staging_param_path = "/meety/v3/staging"
}

data "aws_iam_policy_document" "eso_staging_trust" {
  statement {
    sid     = "EsoControllerOnly"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "AWS"
      identifiers = [module.eso_pod_identity.iam_role_arn]
    }
  }
}

data "aws_iam_policy_document" "eso_staging_read" {
  statement {
    sid     = "ReadStagingParameters"
    actions = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    # 경로 단위 조회(GetParametersByPath)는 경로 자체, 개별 조회는 경로 아래 파라미터에 권한이 필요하다
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.eso_staging_param_path}",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.eso_staging_param_path}/*",
    ]
  }

  # SecureString 복호화는 Parameter Store를 거친 요청에만 허용한다
  statement {
    sid       = "DecryptViaSsm"
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.ssm.target_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "eso_staging" {
  name               = "${local.name_prefix}-eso-staging"
  description        = "ESO staging SecretStore: ${local.eso_staging_param_path}/* read only"
  assume_role_policy = data.aws_iam_policy_document.eso_staging_trust.json

  tags = { Env = "staging" }
}

resource "aws_iam_role_policy" "eso_staging_read" {
  name   = "read-staging-parameters"
  role   = aws_iam_role.eso_staging.id
  policy = data.aws_iam_policy_document.eso_staging_read.json
}
