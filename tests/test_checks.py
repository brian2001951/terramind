"""판정 로직 단위 테스트. 실제 도구 출력을 저장해둔 JSON(tests/data)으로 검사하므로 도구 없이 돈다."""
import json
from pathlib import Path

from checks import FAIL, PASS, TOOL_ERROR, parse_checkov, parse_tflint, parse_validate

DATA = Path(__file__).parent / "data"


def load(name):
    return json.loads((DATA / name).read_text())


# ── validate ──
def test_validate_typo_is_fail_with_line():
    r = parse_validate(load("validate_fail.json"))
    assert r.status == FAIL
    assert r.issues[0].rule == "Unsupported argument"
    assert r.issues[0].line == 14


def test_validate_unclosed_block_is_fail():
    r = parse_validate(load("validate_broken.json"))
    assert r.status == FAIL
    assert r.issues[0].rule == "Unclosed configuration block"


def test_validate_valid_is_pass():
    r = parse_validate({"valid": True, "diagnostics": []})
    assert r.status == PASS


# ── tflint ──
def test_tflint_invalid_instance_type_is_fail():
    r = parse_tflint(load("tflint_fail.json"), returncode=2)
    assert r.status == FAIL
    assert r.issues[0].rule == "aws_instance_invalid_type"


def test_tflint_hcl_error_with_range_is_code_problem():
    r = parse_tflint(load("tflint_broken.json"), returncode=1)
    assert r.status == FAIL


def test_tflint_error_without_range_is_tool_error():
    r = parse_tflint({"issues": [], "errors": [{"message": "plugin load failed"}]}, returncode=1)
    assert r.status == TOOL_ERROR


def test_tflint_clean_is_pass():
    assert parse_tflint({"issues": [], "errors": []}, returncode=0).status == PASS


# ── checkov ──
def test_checkov_failed_checks_is_fail():
    r = parse_checkov(load("checkov_fail.json"))
    assert r.status == FAIL
    assert [i.rule for i in r.issues] == ["CKV_AWS_79", "CKV_AWS_135"]


def test_checkov_parse_error_is_tool_error_not_pass():
    # 실측: 파일이 깨져도 checkov 종료 코드는 0, failed도 0이다. 통과로 판정하면 안 된다.
    r = parse_checkov(load("checkov_parse_error.json"))
    assert r.status == TOOL_ERROR


def test_checkov_no_resources_is_tool_error():
    r = parse_checkov(load("checkov_empty.json"))
    assert r.status == TOOL_ERROR


def test_checkov_list_output_picks_terraform_report():
    data = [{"check_type": "secrets", "summary": {}}, load("checkov_fail.json")]
    assert parse_checkov(data).status == FAIL
