"""TerraMind 실행 진입점: 생성 → 검사 → (실패하면) 수정 → 검사 … 를 반복하고 리포트를 남긴다.

사용법:
    python terramind.py "서울 리전에 VPC와 퍼블릭 서브넷 2개"
    python terramind.py "..." --max-fix 0     # 수정 없이 한 번만 (베이스라인)
"""
import argparse
import json
import os
import time
import zipfile
from dataclasses import asdict
from datetime import datetime
from pathlib import Path

import config
import llm
from checks import FAIL, PASS
from feedback import format_feedback
from pipeline import run_pipeline


def _seed_files(workdir: Path) -> None:
    """요구사항이 로컬 파일(예: lambda.zip)을 전제하면, 그 파일이 없어서 validate가 실패하지 않도록
    최소한의 자리표시 파일을 만들어 둔다. 코드 품질과 무관한 환경 문제를 판정에서 빼기 위함이다."""
    for name in config.SEED_FILES:
        path = workdir / name
        if path.exists():
            continue
        if name.endswith(".zip"):
            with zipfile.ZipFile(path, "w") as z:
                z.writestr("lambda_function.py", "def lambda_handler(event, context):\n    return {}\n")
        else:
            path.write_text("")


def run_terramind(requirement: str, max_fix: int, out_dir: Path, on_progress=None, llm_client=None) -> dict:
    """on_progress(event: dict)를 넘기면 진행 상황을 알려준다 (웹 화면용).
    event 예: {"type": "phase", "phase": "generate"|"check"|"fix", "attempt": n}
              {"type": "attempt", "record": {...}, "code": "..."}"""
    notify = on_progress or (lambda event: None)
    client = llm_client or llm  # 데모 모드에서는 기록 재생기(demo.ReplayLLM)가 들어온다
    workdir = out_dir / "work"
    workdir.mkdir(parents=True, exist_ok=True)
    _seed_files(workdir)
    started = time.monotonic()
    report = {"requirement": requirement, "model": config.MODEL, "max_fix": max_fix, "attempts": []}

    notify({"type": "phase", "phase": "generate", "attempt": 0})
    reply = client.generate(requirement)
    attempt = 0
    while True:
        code, suppressed = llm.remove_suppressions(reply.code)
        (workdir / "main.tf").write_text(code)
        (out_dir / f"attempt_{attempt}.tf").write_text(code)  # 회차별 코드 보관 (추적용)
        (out_dir / f"attempt_{attempt}.raw.txt").write_text(reply.raw)  # LLM 원본 응답

        notify({"type": "phase", "phase": "check", "attempt": attempt})
        pr = run_pipeline(str(workdir))
        report["attempts"].append({
            "attempt": attempt,
            "status": pr.status,
            "stage": pr.stage,
            "suppressions_removed": suppressed,
            "stop_reason": reply.stop_reason,
            "input_tokens": reply.input_tokens,
            "output_tokens": reply.output_tokens,
            "issue_counts": {r.tool: len(r.issues) for r in pr.results},
            "results": [asdict(r) for r in pr.results],
        })
        notify({"type": "attempt", "record": report["attempts"][-1], "code": code})

        # 통과했거나, 도구가 고장 났거나(LLM이 고칠 수 없음), 수정 횟수를 다 썼으면 멈춘다
        if pr.status != FAIL or attempt >= max_fix:
            break
        attempt += 1
        notify({"type": "phase", "phase": "fix", "attempt": attempt})
        reply = client.fix(requirement, code, format_feedback(pr))

    report["final_status"] = pr.status
    report["final_stage"] = pr.stage
    report["fix_rounds"] = attempt
    report["input_tokens"] = sum(a["input_tokens"] for a in report["attempts"])
    report["output_tokens"] = sum(a["output_tokens"] for a in report["attempts"])
    report["seconds"] = round(time.monotonic() - started, 1)
    (out_dir / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2))
    return report


def main() -> int:
    from dotenv import load_dotenv
    load_dotenv()  # .env 파일의 ANTHROPIC_API_KEY를 환경 변수로 올린다
    if not os.environ.get("ANTHROPIC_API_KEY"):
        print("ANTHROPIC_API_KEY가 없습니다. .env.example을 .env로 복사하고 키를 넣으세요.")
        return 2

    parser = argparse.ArgumentParser(description="LLM Terraform generator with deterministic validation loop")
    parser.add_argument("requirement", help="자연어 요구사항")
    parser.add_argument("--max-fix", type=int, default=config.MAX_FIX_ITERS, help="최대 수정 횟수 (0이면 생성만)")
    parser.add_argument("--out", help="결과 폴더 (기본: runs/시각)")
    args = parser.parse_args()

    out = Path(args.out) if args.out else Path("runs") / datetime.now().strftime("%Y%m%d-%H%M%S")
    report = run_terramind(args.requirement, args.max_fix, out)

    for a in report["attempts"]:
        print(f"attempt {a['attempt']}: {a['status']:<10} stage={a['stage']}  issues={a['issue_counts']}")
    print(f"final: {report['final_status']}  fix_rounds={report['fix_rounds']}  "
          f"tokens={report['input_tokens']}+{report['output_tokens']}  {report['seconds']}s")
    print(f"code:   {out / 'work' / 'main.tf'}")
    print(f"report: {out / 'report.json'}")
    return {PASS: 0, FAIL: 1}.get(report["final_status"], 2)


if __name__ == "__main__":
    raise SystemExit(main())
