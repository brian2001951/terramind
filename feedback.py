"""검사 결과를 LLM이 읽기 좋은 짧은 텍스트로 바꾼다."""
from pipeline import PipelineResult


def format_feedback(pr: PipelineResult, max_issues: int = 10) -> str:
    last = pr.results[-1]  # 파이프라인은 처음 실패한 단계에서 멈추므로 마지막이 실패한 단계다
    lines = [f"The Terraform code failed at the `{pr.stage}` stage."]
    for i in last.issues[:max_issues]:
        loc = f"{i.file}:{i.line}" if i.line else (i.file or "-")
        lines.append(f"- [{i.severity}] {i.rule} ({loc}): {i.message}")
    if len(last.issues) > max_issues:
        lines.append(f"- ... and {len(last.issues) - max_issues} more issues")
    return "\n".join(lines)
