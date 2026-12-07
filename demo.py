"""데모 모드: API 크레딧 없이 시연하기 위한 재생기.

LLM 호출만 평가(eval/results) 때 실제로 받은 응답으로 대신하고,
검증(init → validate → tflint → checkov)은 지금 이 PC에서 실제로 다시 돌린다.
그래서 화면의 검사 결과는 진짜이고, 재생되는 것은 LLM이 썼던 코드뿐이다.
"""
import json
import random
from pathlib import Path

from llm import LLMReply

RESULTS = Path("eval/results")
REQUIREMENTS = Path("eval/requirements.jsonl")
# NHN Cloud 참고 아키텍처를 AWS로 옮긴 시연용 시나리오. 평가 통계와 섞지 않으려고 따로 둔다.
SCENARIOS = Path("demo/scenarios")
SCENARIO_LIST = Path("demo/scenarios.jsonl")


def _load(path: Path, results: Path) -> list[dict]:
    items = []
    if not path.exists():
        return items
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        item = json.loads(line)
        if any((results / item["id"]).glob("*/report.json")):
            item["_results"] = str(results)
            items.append(item)
    return items


def recorded_requirements() -> list[dict]:
    """재생할 기록이 있는 요구사항 목록 (id, level, requirement[, title]). 평가셋 다음에 NHN 시나리오."""
    return _load(REQUIREMENTS, RESULTS) + _load(SCENARIO_LIST, SCENARIOS)


def pick_run(requirement: str, max_fix: int) -> Path | None:
    """요구사항 문장이 같은 기록 중 하나를 고른다. 수정 없이(0)는 single, 그 외는 loop 기록.
    single 기록이 없으면(시나리오) loop 기록의 첫 시도만 쓰면 되므로 loop 기록으로 대신한다."""
    mode = "single" if max_fix == 0 else "loop"
    for item in recorded_requirements():
        if item["requirement"].strip() == requirement.strip():
            base = Path(item["_results"]) / item["id"]
            runs = sorted(base.glob(f"{mode}_*/report.json")) or sorted(base.glob("loop_*/report.json"))
            return random.choice(runs).parent if runs else None
    return None


class ReplayLLM:
    """llm 모듈과 같은 generate/fix 함수를 가진 재생기. 회차 순서대로 기록된 코드를 돌려준다."""

    def __init__(self, run_dir: Path):
        self.run_dir = run_dir
        report = json.loads((run_dir / "report.json").read_text())
        self.attempts = report["attempts"]
        self.model = report.get("model", "")  # 이 기록의 코드를 쓴 모델 (화면 배너에 표시)
        self.next = 0

    @property
    def available_fixes(self) -> int:
        return len(self.attempts) - 1

    def _reply(self) -> LLMReply:
        i = min(self.next, len(self.attempts) - 1)  # 기록보다 더 요청하면 마지막 코드를 다시 준다
        self.next += 1
        rec = self.attempts[i]
        code = (self.run_dir / f"attempt_{i}.tf").read_text()
        return LLMReply(code, rec["input_tokens"], rec["output_tokens"],
                        raw=f"[demo replay] {self.run_dir}/attempt_{i}.tf", stop_reason="replay")

    def generate(self, requirement: str) -> LLMReply:
        return self._reply()

    def fix(self, requirement: str, code: str, feedback: str) -> LLMReply:
        return self._reply()
