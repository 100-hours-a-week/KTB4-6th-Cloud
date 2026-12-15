# EKS 클러스터와 platform 노드 그룹 (5단계 3번 아키텍처, 4번 네트워크, 5번 노드, 8번 배포 7.1절)
# - Terraform은 클러스터, platform 노드, EKS 기본 애드온, AWS 쪽 리소스까지 만든다.
#   Karpenter, LBC, KEDA, metrics-server, NodePool, Argo CD는 Argo CD가 v3/deploy/platform/으로 관리한다.
# - 모듈은 terraform-aws-modules/eks를 버전 고정해 쓴다. 공식 IAM 정책을 모듈이 관리해 권한 누락을 줄인다.

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = local.cluster_name
  kubernetes_version = var.kubernetes_version

  # API는 비공개만 둔다. 구축 초기와 비상 시에만 담당자 IP로 공개를 잠시 켠다(4번 6장).
  endpoint_private_access      = true
  endpoint_public_access       = length(var.public_access_cidrs) > 0
  endpoint_public_access_cidrs = var.public_access_cidrs

  vpc_id     = data.aws_vpc.v2.id
  subnet_ids = [for s in aws_subnet.eks : s.id]

  # 접속 권한은 EKS access entry로만 준다(aws-auth ConfigMap을 쓰지 않는다).
  authentication_mode = "API"
  # Pod IAM은 Pod Identity로만 준다(9번 5.1절). IRSA용 OIDC 공급자는 만들지 않는다.
  enable_irsa = false
  # 클러스터를 만든 Cloud 담당자(meety-infra)에게 관리자 권한을 준다(9번 7장).
  enable_cluster_creator_admin_permissions = true
  access_entries = {
    bastion = {
      principal_arn = aws_iam_role.bastion.arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  # 접속용 EC2에서 비공개 API(443)로 들어온다
  security_group_additional_rules = {
    bastion = {
      description              = "Cluster API from access instance"
      protocol                 = "tcp"
      from_port                = 443
      to_port                  = 443
      type                     = "ingress"
      source_security_group_id = aws_security_group.bastion.id
    }
  }

  # Kubernetes Secret은 EKS 기본 암호화(AWS 소유 키)로 충분하다. 고객 관리 KMS 키(월 $1)는 두지 않는다.
  create_kms_key    = false
  encryption_config = null

  # 감사, 인증 로그만 남긴다. api 로그는 양이 많아 CloudWatch 수집 요금이 커서 끈다.
  enabled_log_types                      = ["audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 14

  # Karpenter가 노드 보안 그룹을 찾는 태그
  node_security_group_tags = {
    "karpenter.sh/discovery" = local.cluster_name
  }

  addons = {
    # 노드가 뜨기 전에 있어야 Pod 네트워크와 Pod IAM이 동작한다
    vpc-cni = {
      before_compute = true
      most_recent    = false
      pod_identity_association = [{
        role_arn        = module.vpc_cni_pod_identity.iam_role_arn
        service_account = "aws-node"
      }]
      # NetworkPolicy를 실제로 적용하는 노드 에이전트를 켠다(8번 7.1절, 9번 4장). 끄면 NetworkPolicy가 저장만 되고 막지 않는다.
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
      })
    }
    eks-pod-identity-agent = {
      before_compute = true
      most_recent    = false
    }
    kube-proxy = {
      most_recent = false
    }
    # platform 노드의 taint를 견디도록 toleration을 넣는다. 없으면 Pending이 된다.
    # 2개를 반드시 다른 platform 노드에 둔다(12-14 결정). 애드온 기본값은 "되도록 다른 노드"(preferred)라
    # 켤 때 먼저 Ready가 된 노드 하나에 둘 다 올라갔다(12-14, 12-15). affinity를 적으면 기본 affinity를 대체한다.
    # 배포 전략이 maxUnavailable 1이라 노드 2대에서도 업데이트가 멈추지 않는다(12-15 확인).
    coredns = {
      most_recent = false
      configuration_values = jsonencode({
        nodeSelector = { "worker-group" = "platform" }
        tolerations  = [{ key = "worker-group", operator = "Equal", value = "platform", effect = "NoSchedule" }]
        affinity = {
          podAntiAffinity = {
            requiredDuringSchedulingIgnoredDuringExecution = [{
              labelSelector = { matchLabels = { "k8s-app" = "kube-dns" } }
              topologyKey   = "kubernetes.io/hostname"
            }]
          }
        }
      })
    }
    aws-ebs-csi-driver = {
      most_recent = false
      pod_identity_association = [{
        role_arn        = module.ebs_csi_pod_identity.iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
      # controller 2개도 coredns와 같이 반드시 다른 platform 노드에 둔다
      configuration_values = jsonencode({
        controller = {
          nodeSelector = { "worker-group" = "platform" }
          tolerations  = [{ key = "worker-group", operator = "Equal", value = "platform", effect = "NoSchedule" }]
          affinity = {
            podAntiAffinity = {
              requiredDuringSchedulingIgnoredDuringExecution = [{
                labelSelector = { matchLabels = { app = "ebs-csi-controller" } }
                topologyKey   = "kubernetes.io/hostname"
              }]
            }
          }
        }
      })
    }
  }

  eks_managed_node_groups = merge({
    # 운영 도구(Karpenter, Argo CD, LBC, CoreDNS 등)만 올리는 고정 노드. AZ마다 1대(5번 3장, 6.3절)
    platform = {
      name            = "${local.name_prefix}-platform"
      use_name_prefix = false

      ami_type       = "AL2023_ARM_64_STANDARD"
      instance_types = [var.platform_instance_type]

      # AMI는 locals.tf의 고정 버전을 쓴다
      use_latest_ami_release_version = false
      ami_release_version            = local.node_ami_release_version

      min_size     = 2
      max_size     = 2
      desired_size = 2

      labels = { "worker-group" = "platform" }
      taints = {
        platform = { key = "worker-group", value = "platform", effect = "NO_SCHEDULE" }
      }

      # VPC CNI 권한은 노드 역할이 아니라 Pod Identity로 준다(9번 5.3절). 디버깅용 SSM 접속만 더한다.
      iam_role_attach_cni_policy = false
      iam_role_additional_policies = {
        ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      # 노드 교체는 1대씩 한다
      update_config = { max_unavailable = 1 }

      launch_template_tags = local.common_tags
    }
    },
    # 데이터 저장소(MySQL, Redis, RabbitMQ) 전용 노드 (10번 데이터 설계 3.1절). AZ마다 노드 그룹을 하나씩 둔다.
    # - EBS 볼륨은 만든 AZ에서만 붙는다. 노드 그룹 하나가 두 AZ에 걸치면 교체나 재시작 때 두 대가 한 AZ에 뜰 수 있고,
    #   그러면 다른 AZ 볼륨을 쓰는 Pod가 Pending이 된다. 그래서 그룹마다 서브넷을 하나만 준다(설계는 그룹 1개, 구축 때 변경).
    # - label과 taint는 두 그룹이 같다. Pod는 worker-group=data만 보고, AZ는 볼륨이 정한다.
    # - 3단계는 staging만 올리므로 그룹마다 1대(설계와 같은 m7g.large, On-Demand).
    # - 이름 끝에 인스턴스 크기를 붙인다(예: meety-v3-data-a-medium). 모듈은 노드 그룹을 새로 만든 뒤 기존 그룹을 지우는데
    #   (create_before_destroy), 이름이 같으면 새 그룹을 만들 수 없다. 크기를 바꾸면 이름도 바뀌어 새 그룹이 먼저 뜬다.
    #   같은 크기에서 계열만 바꾸면(예: m7g.medium → t4g.medium) 이름이 같아 실패하므로 그때는 이름 규칙을 다시 본다.
    { for az, subnet in aws_subnet.eks : "data-${local.az_suffix[az]}" => {
      name            = "${local.name_prefix}-data-${local.az_suffix[az]}-${split(".", var.data_instance_type)[1]}"
      use_name_prefix = false

      subnet_ids = [subnet.id]

      ami_type       = "AL2023_ARM_64_STANDARD"
      instance_types = [var.data_instance_type]
      capacity_type  = "ON_DEMAND"

      # AMI는 locals.tf의 고정 버전을 쓴다
      use_latest_ami_release_version = false
      ami_release_version            = local.node_ami_release_version

      min_size     = 1
      max_size     = 1
      desired_size = 1

      labels = { "worker-group" = "data" }
      taints = {
        data = { key = "worker-group", value = "data", effect = "NO_SCHEDULE" }
      }

      iam_role_attach_cni_policy = false
      iam_role_additional_policies = {
        ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      # 버전 업데이트 때 EKS는 같은 AZ에 새 노드를 먼저 띄운 뒤 기존 노드를 비운다. 데이터 노드 교체 순서(Replica 쪽 먼저)는 사람이 정한다
      update_config = { max_unavailable = 1 }

      launch_template_tags = local.common_tags
    } }
  )
}

# Karpenter의 AWS 쪽 리소스: 컨트롤러 역할(Pod Identity), 노드 역할과 access entry, 중단 알림 큐
# Karpenter 컨트롤러와 NodePool 자체는 2단계에서 Argo CD로 올린다.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  iam_role_name            = "${local.name_prefix}-karpenter-controller"
  iam_role_use_name_prefix = false
  # 컨트롤러 정책이 관리형 정책 한도(6,144자)를 넘어 인라인 정책(10,240자)으로 만든다
  enable_inline_policy = true

  node_iam_role_name              = "${local.name_prefix}-karpenter-node"
  node_iam_role_use_name_prefix   = false
  node_iam_role_attach_cni_policy = false
  node_iam_role_additional_policies = {
    ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  queue_name = "${local.name_prefix}-karpenter"

  # 컨트롤러는 kube-system의 karpenter ServiceAccount로 동작한다
  create_pod_identity_association = true
  namespace                       = "kube-system"
  service_account                 = "karpenter"
}
