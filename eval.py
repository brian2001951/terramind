"""평가: 같은 요구사항을 single(수정 없음) vs loop(최대 MAX_FIX_ITERS회 수정)로 반복 실행해 비교한다.

사용법:
    python eval.py                         # eval/requirements.jsonl 전체, 모드별 3회 반복
    python eval.py --repeats 1 --limit 2   # 빠른 시험 실행
    python eval.py --workers 3             # 병렬 실행
이미 report.json이 있는 실행은 다시 돌리지 않는다 (중단 후 같은 명령으로 이어하기).
결과: eval/results/results.csv + 콘솔 요약표
"""
import argparse
import csv
import json
import threading
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

import config
from terramind import run_terramind

MODES = {"single": 0, "loop": config.MAX_FIX_ITERS}
_print_lock = threading.Lock()


def run_one(item: dict, mode: str, rep: int, out_root: Path) -> dict:
    out_dir = out_root / item["id"] / f"{mode}_{rep}"
    report_path = out_dir / "report.json"
    if report_path.exists():  # 이어하기: 이미 끝난 실행은 결과만 읽는다
        r = json.loads(report_path.read_text())
    else:
        try:
            r = run_terramind(item["requirement"], MODES[mode], out_dir)
        except Exception as exc:  # API 오류(크레딧 부족, 요청 한도 등): 이 실행만 건너뛰고 나중에 이어서 돌린다
            with _print_lock:
                print(f"[{item['id']}] {mode} #{rep}: SKIPPED ({type(exc).__name__}: {str(exc)[:120]})", flush=True)
            return None

    first = r["attempts"][0]
    row = {
        "id": item["id"], "level": item["level"], "mode": mode, "rep": rep,
        "final_status": r["final_status"], "final_stage": r["final_stage"] or "",
        "first_status": first["status"], "first_stage": first["stage"] or "",
        "fix_rounds": r["fix_rounds"],
        "first_checkov_issues": first["issue_counts"].get("checkov", ""),
        "suppressions_removed": sum(a["suppressions_removed"] for a in r["attempts"]),
        "input_tokens": r["input_tokens"], "output_tokens": r["output_tokens"],
        "seconds": r["seconds"],
    }
    with _print_lock:
        print(f"[{item['id']}] {mode} #{rep}: {r['final_status']} "
              f"(first={first['status']}/{first['stage']}, fix_rounds={r['fix_rounds']})", flush=True)
    return row


def main() -> None:
    from dotenv import load_dotenv
    load_dotenv()

    parser = argparse.ArgumentParser()
    parser.add_argument("--set", default="eval/requirements.jsonl")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--limit", type=int, default=None, help="앞에서부터 N개만")
    parser.add_argument("--workers", type=int, default=1, help="동시에 실행할 개수")
    parser.add_argument("--out", default="eval/results")
    args = parser.parse_args()

    items = [json.loads(line) for line in Path(args.set).read_text().splitlines() if line.strip()]
    items = items[: args.limit] if args.limit else items
    out_root = Path(args.out)
    jobs = [(item, mode, rep) for item in items for mode in MODES for rep in range(args.repeats)]

    rows = []
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [pool.submit(run_one, item, mode, rep, out_root) for item, mode, rep in jobs]
        for f in as_completed(futures):
            rows.append(f.result())

    skipped = sum(r is None for r in rows)
    rows = [r for r in rows if r is not None]
    if skipped:
        print(f"\n{skipped}회는 API 오류로 건너뜀. 같은 명령을 다시 실행하면 그 부분만 이어서 돈다.")
    if not rows:
        return
    rows.sort(key=lambda r: (r["id"], r["mode"], r["rep"]))
    out_root.mkdir(parents=True, exist_ok=True)
    csv_path = out_root / "results.csv"
    with csv_path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)

    summarize(rows)
    print(f"\nsaved: {csv_path}")


def summarize(rows: list[dict]) -> None:
    groups = defaultdict(list)
    for r in rows:
        groups[(r["mode"], r["level"])].append(r)
        groups[(r["mode"], "ALL")].append(r)

    print(f"\n{'mode':<7} {'level':<7} {'n':>3} {'pass%':>6} {'tool_err':>8} {'avg_fix':>7} {'avg_tokens':>10} {'avg_sec':>7}")
    for (mode, level), g in sorted(groups.items()):
        n = len(g)
        pass_rate = 100 * sum(r["final_status"] == "pass" for r in g) / n
        tool_err = sum(r["final_status"] == "tool_error" for r in g)
        avg_fix = sum(r["fix_rounds"] for r in g) / n
        avg_tok = sum(r["input_tokens"] + r["output_tokens"] for r in g) / n
        avg_sec = sum(r["seconds"] for r in g) / n
        print(f"{mode:<7} {level:<7} {n:>3} {pass_rate:>5.0f}% {tool_err:>8} {avg_fix:>7.2f} {avg_tok:>10.0f} {avg_sec:>7.1f}")


if __name__ == "__main__":
    main()
