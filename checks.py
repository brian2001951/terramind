"""도구별로 실행하고, 출력(JSON)을 해석해서 PASS / FAIL / TOOL_ERROR로 판정한다.

판정 규칙은 Step 2~3에서 직접 측정한 값에 근거한다.
- validate: JSON의 valid 값으로 판정
- tflint:   이슈가 하나라도 있으면 FAIL. range 없는 error는 도구 문제
- checkov:  종료 코드를 믿지 않는다. parsing_errors > 0 이거나 검사한 리소스가 0개면 TOOL_ERROR
            (파일이 깨져도 checkov는 종료 코드 0을 돌려주는 것을 실측함)
parse_* 함수는 도구 없이도 테스트할 수 있게 실행과 분리해 두었다.
"""
import json
import threading
from dataclasses import dataclass, field
from pathlib import Path

import config
from runner import run

PASS, FAIL, TOOL_ERROR = "pass", "fail", "tool_error"

# 여러 작업을 동시에 돌리면 provider 캐시의 같은 실행 파일을 init이 쓰는 동안 validate가 실행하려다
# "text file busy"로 실패한다(실측). terraform init과 validate는 한 번에 하나씩만 돌린다.
_terraform_lock = threading.Lock()


@dataclass
class Issue:
    tool: str
    rule: str
    severity: str
    message: str
    file: str = ""
    line: int | None = None


@dataclass
class CheckResult:
    tool: str
    status: str
    issues: list[Issue] = field(default_factory=list)
    detail: str = ""  # TOOL_ERROR일 때 이유


def _tool_error(tool: str, detail: str) -> CheckResult:
    return CheckResult(tool, TOOL_ERROR, detail=detail)


def _load_json(text: str):
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return None


def _tail(text: str, n: int = 1500) -> str:
    return text.strip()[-n:]


# ── terraform init ────────────────────────────────────────────
def check_init(workdir: str) -> CheckResult:
    config.PLUGIN_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    env = {"TF_PLUGIN_CACHE_DIR": str(config.PLUGIN_CACHE_DIR), "TF_IN_AUTOMATION": "1"}
    with _terraform_lock:
        r = run(["terraform", "init", "-input=false", "-no-color", "-backend=false"],
                workdir, config.TOOL_TIMEOUT, env)
    if r.tool_error:
        return _tool_error("init", r.tool_error)
    if r.returncode == 0:
        return CheckResult("init", PASS)
    # init 실패는 코드 문제(문법, 잘못된 provider 주소·버전)일 수도, 네트워크 문제일 수도 있다.
    # 일단 FAIL로 두고, pipeline이 validate -json으로 구조화된 진단을 한 번 더 얻는다.
    return CheckResult("init", FAIL, [Issue("init", "init_failed", "error", _tail(r.stderr))])


# ── terraform validate ────────────────────────────────────────
def parse_validate(data: dict) -> CheckResult:
    issues = []
    for d in data.get("diagnostics", []):
        rng = d.get("range") or {}
        issues.append(Issue(
            tool="validate",
            rule=d.get("summary", ""),
            severity=d.get("severity", ""),
            message=d.get("detail") or d.get("summary", ""),
            file=rng.get("filename", ""),
            line=(rng.get("start") or {}).get("line"),
        ))
    # 경고만 있고 valid=true면 통과. 경고는 기록으로 남긴다.
    return CheckResult("validate", PASS if data["valid"] else FAIL, issues)


def check_validate(workdir: str) -> CheckResult:
    with _terraform_lock:
        r = run(["terraform", "validate", "-json", "-no-color"], workdir, config.TOOL_TIMEOUT)
    if r.tool_error:
        return _tool_error("validate", r.tool_error)
    data = _load_json(r.stdout)
    if not isinstance(data, dict) or "valid" not in data:
        return _tool_error("validate", "unexpected output: " + _tail(r.stderr or r.stdout, 500))
    return parse_validate(data)


# ── tflint ────────────────────────────────────────────────────
def ensure_tflint_config(workdir: str) -> None:
    path = Path(workdir) / ".tflint.hcl"
    if not path.exists():
        path.write_text(config.TFLINT_CONFIG)


def check_tflint_init(workdir: str) -> CheckResult:
    r = run(["tflint", "--init"], workdir, config.TOOL_TIMEOUT)
    if r.tool_error:
        return _tool_error("tflint", r.tool_error)
    if r.returncode != 0:
        return _tool_error("tflint", "plugin install failed: " + _tail(r.stderr or r.stdout, 500))
    return CheckResult("tflint_init", PASS)


def parse_tflint(data: dict, returncode: int) -> CheckResult:
    issues, tool_problems = [], []
    for i in data.get("issues", []):
        rng = i.get("range") or {}
        issues.append(Issue(
            tool="tflint",
            rule=(i.get("rule") or {}).get("name", ""),
            severity=(i.get("rule") or {}).get("severity", ""),
            message=i.get("message", ""),
            file=rng.get("filename", ""),
            line=(rng.get("start") or {}).get("line"),
        ))
    for e in data.get("errors", []):
        rng = e.get("range")
        if rng:  # 위치가 있으면 코드 문제 (예: 괄호 짝이 안 맞음)
            issues.append(Issue("tflint", e.get("summary", "hcl_error"), e.get("severity", "error"),
                                e.get("message", ""), rng.get("filename", ""),
                                (rng.get("start") or {}).get("line")))
        else:    # 위치가 없으면 도구 문제 (예: 플러그인 로드 실패)
            tool_problems.append(e.get("message", ""))

    if tool_problems:
        return _tool_error("tflint", "; ".join(tool_problems))
    if issues:
        return CheckResult("tflint", FAIL, issues)
    if returncode == 0:
        return CheckResult("tflint", PASS)
    return _tool_error("tflint", f"unexpected exit code {returncode} with no issues")


def check_tflint(workdir: str) -> CheckResult:
    r = run(["tflint", "--format=json"], workdir, config.TOOL_TIMEOUT)
    if r.tool_error:
        return _tool_error("tflint", r.tool_error)
    data = _load_json(r.stdout)
    if not isinstance(data, dict):
        return _tool_error("tflint", "unexpected output: " + _tail(r.stderr or r.stdout, 500))
    return parse_tflint(data, r.returncode)


# ── checkov ───────────────────────────────────────────────────
def parse_checkov(data) -> CheckResult:
    if isinstance(data, list):  # 여러 검사기가 결과를 내면 목록으로 온다
        data = next((d for d in data if d.get("check_type") == "terraform"), None)
        if data is None:
            return _tool_error("checkov", "no terraform report in output")

    summary = data.get("summary", data)  # 리소스가 0개면 summary만 단독으로 온다 (실측)
    if summary.get("parsing_errors", 0) > 0:
        return _tool_error("checkov", "checkov could not parse the files")
    if summary.get("resource_count", 0) == 0:
        return _tool_error("checkov", "no resources were scanned")

    issues = []
    for c in data.get("results", {}).get("failed_checks", []):
        lines = c.get("file_line_range") or [None]
        issues.append(Issue(
            tool="checkov",
            rule=c.get("check_id", ""),
            severity="error",
            message=f'{c.get("check_name", "")} (resource: {c.get("resource", "")})',
            file=c.get("file_path", "").lstrip("/"),
            line=lines[0],
        ))
    return CheckResult("checkov", FAIL if summary.get("failed", 0) > 0 else PASS, issues)


def check_checkov(workdir: str) -> CheckResult:
    cmd = ["checkov", "-d", ".", "--framework", "terraform", "-o", "json", "--quiet"]
    if config.CHECKOV_SKIP:
        cmd += ["--skip-check", ",".join(config.CHECKOV_SKIP)]
    r = run(cmd, workdir, config.TOOL_TIMEOUT)
    if r.tool_error:
        return _tool_error("checkov", r.tool_error)
    data = _load_json(r.stdout)
    if data is None:
        return _tool_error("checkov", "unexpected output: " + _tail(r.stderr or r.stdout, 500))
    return parse_checkov(data)
