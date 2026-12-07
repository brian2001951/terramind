"""외부 명령(terraform, tflint, checkov)을 실행하고 결과를 담아 돌려준다.

판정은 하지 않는다. "실행 → 종료 코드, stdout, stderr 받기"만 한다.
도구 자체를 실행할 수 없으면 tool_error에 이유를 적는다.
"""
import os
import subprocess
from dataclasses import dataclass
from pathlib import Path


@dataclass
class RunResult:
    returncode: int
    stdout: str
    stderr: str
    tool_error: str | None = None  # None이면 명령이 정상적으로 실행됐다는 뜻


def run(cmd: list[str], cwd: str, timeout: int = 300, env: dict | None = None) -> RunResult:
    if not Path(cwd).is_dir():
        return RunResult(-1, "", "", tool_error=f"workdir not found: {cwd}")

    full_env = {**os.environ, **(env or {})}  # 현재 환경 변수에 추가 값을 덧붙인다
    try:
        completed = subprocess.run(
            cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=full_env,
        )
    except FileNotFoundError:
        return RunResult(-1, "", "", tool_error=f"not installed: {cmd[0]}")
    except subprocess.TimeoutExpired:
        return RunResult(-1, "", "", tool_error=f"timeout after {timeout}s: {cmd[0]}")

    return RunResult(completed.returncode, completed.stdout, completed.stderr)


if __name__ == "__main__":
    r = run(["terraform", "version"], cwd=".")
    print("returncode:", r.returncode)
    print("tool_error:", r.tool_error)
    print("stdout:", r.stdout[:200])
