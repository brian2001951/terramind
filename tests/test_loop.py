"""수정 루프 로직 테스트. LLM 대신 정해진 답을 돌려주는 가짜 함수를 끼워 넣어 API 없이 검사한다."""
import shutil
from pathlib import Path

import pytest

import llm
from llm import LLMReply, remove_suppressions
from terramind import run_terramind

FIXTURES = Path(__file__).parent.parent / "fixtures"
GOOD = (FIXTURES / "good" / "main.tf").read_text()
BROKEN = (FIXTURES / "broken" / "main.tf").read_text()

needs_tools = pytest.mark.skipif(
    any(shutil.which(t) is None for t in ["terraform", "tflint", "checkov"]),
    reason="terraform/tflint/checkov not installed",
)


def test_remove_suppressions():
    code = 'resource "x" "y" {\n  #checkov:skip=CKV_AWS_8:nope\n  a = 1\n}\n'
    cleaned, removed = remove_suppressions(code)
    assert removed == 1
    assert "checkov:skip" not in cleaned


@needs_tools
def test_loop_fixes_broken_code(monkeypatch, tmp_path):
    monkeypatch.setattr(llm, "generate", lambda req: LLMReply(BROKEN, 10, 10))
    monkeypatch.setattr(llm, "fix", lambda req, code, fb: LLMReply(GOOD, 10, 10))
    report = run_terramind("test", max_fix=3, out_dir=tmp_path)
    assert report["final_status"] == "pass"
    assert report["fix_rounds"] == 1
    assert [a["stage"] for a in report["attempts"]] == ["validate", None]


@needs_tools
def test_single_mode_does_not_fix(monkeypatch, tmp_path):
    monkeypatch.setattr(llm, "generate", lambda req: LLMReply(BROKEN, 10, 10))
    monkeypatch.setattr(llm, "fix", lambda *a: pytest.fail("fix must not be called when max_fix=0"))
    report = run_terramind("test", max_fix=0, out_dir=tmp_path)
    assert report["final_status"] == "fail"
    assert report["fix_rounds"] == 0
