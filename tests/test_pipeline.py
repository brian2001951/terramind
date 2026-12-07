"""실제 도구(terraform, tflint, checkov)로 샘플 코드를 검사하는 통합 테스트.
도구가 설치돼 있지 않으면 건너뛴다. 처음 실행은 provider 다운로드 때문에 느리다."""
import shutil
from pathlib import Path

import pytest

from checks import FAIL, PASS, TOOL_ERROR
from pipeline import run_pipeline

FIXTURES = Path(__file__).parent.parent / "fixtures"
TOOLS = ["terraform", "tflint", "checkov"]

pytestmark = pytest.mark.skipif(
    any(shutil.which(t) is None for t in TOOLS), reason="terraform/tflint/checkov not installed"
)


def run_fixture(name, tmp_path):
    shutil.copy(FIXTURES / name / "main.tf", tmp_path / "main.tf")  # 원본을 더럽히지 않도록 복사본 검사
    return run_pipeline(str(tmp_path))


@pytest.mark.parametrize("name, status, stage", [
    ("good", PASS, None),
    ("broken", FAIL, "validate"),
    ("invalid_type", FAIL, "tflint"),
    ("insecure", FAIL, "checkov"),
])
def test_fixture(name, status, stage, tmp_path):
    pr = run_fixture(name, tmp_path)
    assert (pr.status, pr.stage) == (status, stage)
    assert pr.status != TOOL_ERROR
