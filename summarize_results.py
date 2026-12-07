"""평가 결과(eval/results)를 보고서용 마크다운 표로 정리한다.

사용법:  python summarize_results.py   →  eval/results/summary.md
"""
import csv
import json
from collections import Counter, defaultdict
from pathlib import Path

import config

RESULTS = Path("eval/results")
LEVELS = ["easy", "medium", "hard", "ALL"]
# Claude Haiku 5.5 공개 가격 (프롬프트 10만 토큰 이하, USD / 100만 토큰)
PRICE_IN, PRICE_OUT = 0.10, 0.50


def pct(n, d):
    return f"{100 * n / d:.0f}%" if d else "-"


def main() -> None:
    rows = list(csv.DictReader((RESULTS / "results.csv").open()))
    for r in rows:
        for k in ("fix_rounds", "input_tokens", "output_tokens", "suppressions_removed"):
            r[k] = int(r[k])
        r["seconds"] = float(r["seconds"])

    by = defaultdict(list)
    for r in rows:
        by[(r["mode"], r["level"])].append(r)
        by[(r["mode"], "ALL")].append(r)

    out = ["# TerraMind 평가 결과", ""]
    n_items = len({r["id"] for r in rows})
    reps = max(int(r["rep"]) for r in rows) + 1
    out += [f"- 요구사항 {n_items}개 × 모드 2개(single, loop) × 반복 {reps}회 = 실행 {len(rows)}회",
            f"- 모델: `{config.MODEL}`, loop 최대 수정 {config.MAX_FIX_ITERS}회",
            f"- 보류한 checkov 규칙 {len(config.CHECKOV_SKIP)}개 (두 모드에 동일 적용, 목록은 config.py)", ""]

    out += ["## 1. 최종 통과율", "", "| 난이도 | single | loop | 차이 |", "|---|---|---|---|"]
    for lv in LEVELS:
        s, l = by[("single", lv)], by[("loop", lv)]
        sp = sum(r["final_status"] == "pass" for r in s)
        lp = sum(r["final_status"] == "pass" for r in l)
        diff = (100 * lp / len(l) - 100 * sp / len(s)) if s and l else 0
        out.append(f"| {lv} | {pct(sp, len(s))} ({sp}/{len(s)}) | {pct(lp, len(l))} ({lp}/{len(l)}) | {diff:+.0f}%p |")

    out += ["", "## 2. 첫 시도가 멈춘 단계 (두 모드 합계, 첫 생성은 조건이 같음)", "",
            "| 단계 | 횟수 | 비율 |", "|---|---|---|"]
    first = Counter(r["first_stage"] or "pass" for r in rows)
    for stage in ["pass", "init", "validate", "tflint", "checkov"]:
        out.append(f"| {stage} | {first.get(stage, 0)} | {pct(first.get(stage, 0), len(rows))} |")

    out += ["", "## 3. loop 모드 상세", "",
            "| 난이도 | 평균 수정 횟수 | 첫 시도 실패 → 최종 통과 | 도구 오류 | 평균 시간(초) |",
            "|---|---|---|---|---|"]
    for lv in LEVELS:
        l = by[("loop", lv)]
        first_fail = [r for r in l if r["first_status"] == "fail"]
        rescued = sum(r["final_status"] == "pass" for r in first_fail)
        tool_err = sum(r["final_status"] == "tool_error" for r in l)
        avg_fix = sum(r["fix_rounds"] for r in l) / len(l)
        avg_sec = sum(r["seconds"] for r in l) / len(l)
        out.append(f"| {lv} | {avg_fix:.2f} | {rescued}/{len(first_fail)} ({pct(rescued, len(first_fail))}) "
                   f"| {tool_err} | {avg_sec:.0f} |")

    out += ["", "## 4. 비용 (실측 토큰 × 공개 가격)", "",
            "| 모드 | 실행당 평균 토큰 (입력+출력) | 실행당 평균 비용 | 전체 비용 |", "|---|---|---|---|"]
    for mode in ["single", "loop"]:
        g = by[(mode, "ALL")]
        tin = sum(r["input_tokens"] for r in g)
        tout = sum(r["output_tokens"] for r in g)
        cost = tin / 1e6 * PRICE_IN + tout / 1e6 * PRICE_OUT
        out.append(f"| {mode} | {(tin + tout) / len(g):.0f} | ${cost / len(g):.4f} | ${cost:.3f} |")

    # loop에서 첫 시도에 걸렸다가 최종 코드에서는 사라진 규칙 = LLM이 고친 규칙
    fixed, remaining = Counter(), Counter()
    for report_path in RESULTS.glob("*/loop_*/report.json"):
        rep = json.loads(report_path.read_text())
        rules = [{i["rule"] for res in a["results"] for i in res["issues"]
                  if res["tool"] in ("tflint", "checkov")} for a in rep["attempts"]]
        fixed.update(rules[0] - rules[-1])
        remaining.update(rules[-1])
    out += ["", "## 5. loop가 고친 규칙 / 끝까지 남은 규칙 (상위 10개)", "",
            "| 고친 규칙 | 횟수 | | 남은 규칙 | 횟수 |", "|---|---|---|---|---|"]
    f10, r10 = fixed.most_common(10), remaining.most_common(10)
    for i in range(max(len(f10), len(r10))):
        a = f10[i] if i < len(f10) else ("", "")
        b = r10[i] if i < len(r10) else ("", "")
        out.append(f"| {a[0]} | {a[1]} | | {b[0]} | {b[1]} |")

    supp = sum(r["suppressions_removed"] for r in rows)
    out += ["", f"LLM이 넣은 검사 무력화 주석(checkov:skip, tflint-ignore)을 제거한 횟수: {supp}줄", ""]

    (RESULTS / "summary.md").write_text("\n".join(out))
    print("\n".join(out))


if __name__ == "__main__":
    main()
