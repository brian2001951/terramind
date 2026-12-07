"""TerraMind 전역 설정. 바뀔 수 있는 값은 전부 여기에 모은다."""
import os
from pathlib import Path

# LLM
MODEL = os.environ.get("TERRAMIND_MODEL", "claude-haiku-5-5")
MAX_TOKENS = 16000  # 4096일 때 큰 구성(ALB+ASG 등)의 코드가 중간에 잘리는 것을 사전 실행에서 확인함
MAX_FIX_ITERS = 3   # 첫 생성 이후 최대 수정 횟수

# 외부 도구
TOOL_TIMEOUT = 300  # 초
PLUGIN_CACHE_DIR = Path.home() / ".terraform.d" / "plugin-cache"  # provider를 매번 다시 받지 않도록

TFLINT_CONFIG = """plugin "aws" {
  enabled = true
  version = "0.45.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
"""

# 요구사항이 로컬 파일을 전제할 때(예: Lambda 배포 zip) 작업 폴더에 미리 넣어 둘 자리표시 파일 이름
SEED_FILES = ["lambda.zip"]

# 의도적으로 보류한 checkov 규칙과 그 이유. 두 모드(single, loop)에 똑같이 적용한다.
# 기준: 실습 범위를 넘는 비용·추가 인프라 / 요구사항과 정면 충돌 / 연쇄 오탐 / 오탐
CHECKOV_SKIP = {
    # 비용 또는 추가 인프라가 필요한 운영 권장 사항
    "CKV_AWS_126": "EC2 detailed monitoring is a paid option",
    "CKV_AWS_118": "RDS enhanced monitoring is a paid option",
    "CKV2_AWS_11": "VPC flow logs add storage cost",
    "CKV_AWS_144": "S3 cross-region replication needs a second bucket in another region",
    "CKV2_AWS_62": "S3 event notifications need a target that the requirement does not ask for",
    "CKV2_AWS_61": "S3 lifecycle policy is a retention decision, not a security control",
    "CKV_AWS_300": "follows from the S3 lifecycle policy above",
    "CKV_AWS_18": "S3 access logging needs a log bucket, which itself is then flagged (recursion)",
    "CKV_AWS_86": "CloudFront access logging needs a log bucket",
    "CKV_AWS_68": "CloudFront WAF is a paid add-on",
    "CKV2_AWS_47": "depends on the WAF add-on above",
    "CKV_AWS_310": "CloudFront origin failover needs a second origin",
    "CKV_AWS_374": "geo restriction is a business decision",
    "CKV2_AWS_42": "a custom TLS certificate needs a registered domain",
    # 고객 관리형 키(CMK) 요구: AWS 관리형 키로 이미 암호화되며, CMK를 추가하면 키 비용과
    # 키 정책이 생기고 그 정책의 Resource "*"가 IAM 규칙(CKV_AWS_109/111/356)에 오탐으로 걸린다
    "CKV_AWS_119": "DynamoDB is encrypted with an AWS-managed key by default",
    "CKV2_AWS_73": "SQS server-side encryption with an AWS-managed key is enabled",
    "CKV_AWS_189": "EBS encryption with an AWS-managed key is enabled",
    "CKV_AWS_158": "CloudWatch Logs are encrypted by default",
    "CKV_AWS_145": "S3 buckets are encrypted with SSE-S3 by default",
    "CKV2_AWS_64": "an explicit KMS key policy triggers wildcard false positives; the default key policy is used",
    # 요구사항과 정면 충돌
    "CKV_AWS_130": "public subnets that the requirement asks for assign public IPs by design",
    "CKV_AWS_88": "instances in a requested public subnet need a public IP",
    "CKV_AWS_338": "log retention is set by the requirement (e.g. 30 days), not fixed at one year",
    # 오탐 또는 보안과 무관
    "CKV_AWS_135": "t3 and newer families are EBS-optimized by default (false positive)",
    "CKV_AWS_394": "pinning availability-zone identity is a stability style rule, not a security control",
    "CKV2_AWS_41": "eval instances do not call AWS APIs, so no IAM role is needed",
}
