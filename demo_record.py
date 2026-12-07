"""데모 시나리오 기록 도구 (크레딧 없이 시나리오를 만들 때 사용).

LLM 자리에 사람이(또는 다른 모델이) 쓴 코드 파일을 넣고, 검사 루프는 TerraMind 그대로 돌린다.
    python demo_record.py check n01    # drafts/의 마지막 attempt_K.tf만 검사하고 LLM용 피드백을 출력
    python demo_record.py record n01   # drafts/attempt_0..K.tf를 순서대로 루프에 넣어 loop_0/ 기록 생성
"""
import json
import shutil
import sys
import tempfile
from pathlib import Path

from feedback import format_feedback
from llm import LLMReply
from pipeline import run_pipeline
from terramind import _seed_files, run_terramind

ROOT = Path("demo/scenarios")
AUTHOR = "claude-opus-5-5 (Claude Code 세션에서 직접 작성)"


def _drafts(sid: str) -> list[Path]:
    d = ROOT / sid / "drafts"
    return sorted(d.glob("attempt_*.tf"), key=lambda p: int(p.stem.split("_")[1]))


def _requirement(sid: str) -> str:
    for line in Path("demo/scenarios.jsonl").read_text().splitlines():
        item = json.loads(line)
        if item["id"] == sid:
            return item["requirement"]
    raise SystemExit(f"unknown scenario {sid}")


class DraftLLM:
    """drafts/attempt_N.tf를 순서대로 돌려주는 LLM 대역."""

    def __init__(self, files: list[Path]):
        self.files, self.next = files, 0

    def _reply(self) -> LLMReply:
        path = self.files[min(self.next, len(self.files) - 1)]
        self.next += 1
        return LLMReply(path.read_text(), 0, 0, raw=f"[{AUTHOR}] {path.name}", stop_reason="authored")

    def generate(self, requirement):
        return self._reply()

    def fix(self, requirement, code, feedback):
        return self._reply()


def check(sid: str) -> int:
    last = _drafts(sid)[-1]
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        shutil.copy(last, work / "main.tf")
        _seed_files(work)
        pr = run_pipeline(str(work))
    print(f"{sid} {last.name}: {pr.status} stage={pr.stage}")
    if pr.status != "pass":
        print(format_feedback(pr))
    return 0 if pr.status == "pass" else 1


def record(sid: str) -> int:
    files = _drafts(sid)
    out = ROOT / sid / "loop_0"
    shutil.rmtree(out, ignore_errors=True)
    report = run_terramind(_requirement(sid), len(files) - 1, out, llm_client=DraftLLM(files))
    report["model"] = AUTHOR
    (out / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
    shutil.rmtree(out / "work", ignore_errors=True)
    print(f"{sid}: final={report['final_status']} fixes={report['fix_rounds']} {report['seconds']}s")
    return 0 if report["final_status"] == "pass" else 1


if __name__ == "__main__":
    cmd, sid = sys.argv[1], sys.argv[2]
    raise SystemExit({"check": check, "record": record}[cmd](sid))
