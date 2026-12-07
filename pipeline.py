"""검사 순서를 정하고, 처음으로 통과하지 못한 단계에서 멈춘다.

순서: init → validate → tflint → checkov
validate를 앞에 두는 이유: 구조가 깨진 코드를 checkov는 조용히 무시하거나 종료 코드 0을 준다 (실측).
"""
from dataclasses import dataclass

from checks import (FAIL, PASS, TOOL_ERROR, CheckResult, check_checkov, check_init,
                    check_tflint, check_tflint_init, check_validate, ensure_tflint_config)


@dataclass
class PipelineResult:
    status: str             # pass / fail / tool_error
    stage: str | None       # 처음으로 통과하지 못한 단계 (통과면 None)
    results: list[CheckResult]


def run_pipeline(workdir: str) -> PipelineResult:
    results: list[CheckResult] = []

    init = check_init(workdir)
    results.append(init)
    if init.status == TOOL_ERROR:
        return PipelineResult(TOOL_ERROR, "init", results)

    # init이 실패해도 validate는 돌린다. 문법 오류면 validate -json이 줄 번호까지 알려준다 (실측).
    validate = check_validate(workdir)
    results.append(validate)
    if validate.status != PASS:
        return PipelineResult(validate.status, "validate", results)
    if init.status == FAIL:  # 문법은 맞는데 init만 실패 (provider 주소·버전 문제 등)
        return PipelineResult(FAIL, "init", results)

    ensure_tflint_config(workdir)
    tflint_init = check_tflint_init(workdir)
    if tflint_init.status != PASS:
        results.append(tflint_init)
        return PipelineResult(TOOL_ERROR, "tflint", results)

    tflint = check_tflint(workdir)
    results.append(tflint)
    if tflint.status != PASS:
        return PipelineResult(tflint.status, "tflint", results)

    checkov = check_checkov(workdir)
    results.append(checkov)
    if checkov.status != PASS:
        return PipelineResult(checkov.status, "checkov", results)

    return PipelineResult(PASS, None, results)


if __name__ == "__main__":
    import sys
    pr = run_pipeline(sys.argv[1] if len(sys.argv) > 1 else ".")
    print("status:", pr.status, "| stage:", pr.stage)
    for res in pr.results:
        print(f"  {res.tool:<11} {res.status:<10} issues={len(res.issues)} {res.detail}")
        for i in res.issues[:5]:
            print(f"      - [{i.severity}] {i.rule} ({i.file}:{i.line}) {i.message[:80]}")
