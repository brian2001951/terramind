"""평가 결과 그래프: 난이도별 최종 통과율 (single vs loop) → eval/results/pass_rate.png"""
import csv
from collections import defaultdict
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager

RESULTS = Path("eval/results")
LEVELS = [("easy", "쉬움"), ("medium", "보통"), ("hard", "어려움"), ("ALL", "전체")]
SERIES = [("single", "한 번 생성 (single)", "#257de0"), ("loop", "검증 루프 (loop)", "#f47230")]
TEXT, MUTED, GRID = "#191919", "#666666", "#e6e6e6"

for name in ("Noto Sans CJK KR", "NanumGothic", "Malgun Gothic"):
    if any(name in f.name for f in font_manager.fontManager.ttflist):
        plt.rcParams["font.family"] = name
        break


def main() -> None:
    rows = list(csv.DictReader((RESULTS / "results.csv").open()))
    rate = defaultdict(lambda: [0, 0])
    for r in rows:
        for lv in (r["level"], "ALL"):
            rate[(r["mode"], lv)][0] += r["final_status"] == "pass"
            rate[(r["mode"], lv)][1] += 1

    fig, ax = plt.subplots(figsize=(8, 4.5), dpi=150)
    width, gap = 0.36, 0.02
    for k, (mode, label, color) in enumerate(SERIES):
        xs = [i + (k - 0.5) * (width + gap) for i in range(len(LEVELS))]
        vals = [100 * rate[(mode, lv)][0] / rate[(mode, lv)][1] for lv, _ in LEVELS]
        bars = ax.bar(xs, vals, width, color=color, label=label, zorder=2)
        for b, v in zip(bars, vals):  # 주황 막대는 대비가 낮아 값을 직접 표시한다
            ax.text(b.get_x() + b.get_width() / 2, v + 1.5, f"{v:.0f}%", ha="center", va="bottom",
                    fontsize=9, color=TEXT)

    ax.set_xticks(range(len(LEVELS)), [ko for _, ko in LEVELS], color=TEXT)
    ax.set_ylim(0, 108)
    ax.set_yticks([0, 25, 50, 75, 100], ["0%", "25%", "50%", "75%", "100%"], color=MUTED, fontsize=9)
    ax.set_ylabel("최종 통과율", color=MUTED)
    ax.set_title("난이도별 최종 통과율: 한 번 생성 vs 검증 루프", color=TEXT, fontsize=12, loc="left", pad=30)
    ax.grid(axis="y", color=GRID, linewidth=0.8, zorder=0)
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    ax.spines["bottom"].set_color(GRID)
    ax.tick_params(axis="both", length=0)
    ax.legend(frameon=False, loc="lower left", bbox_to_anchor=(0, 1.0), fontsize=9, ncols=2, borderaxespad=0.3)
    n = len({r["id"] for r in rows})
    reps = max(int(r["rep"]) for r in rows) + 1
    fig.text(0.01, 0.01, f"요구사항 {n}개 × 모드별 {reps}회 반복. 통과 = validate, tflint, checkov 모두 통과",
             color=MUTED, fontsize=8)
    fig.tight_layout(rect=(0, 0.03, 1, 1))
    out = RESULTS / "pass_rate.png"
    fig.savefig(out)
    print(f"saved: {out}")


if __name__ == "__main__":
    main()
