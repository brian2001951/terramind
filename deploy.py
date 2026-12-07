"""검증을 통과한 코드를 실제 AWS에 배포하는 단계 (사용자가 버튼을 눌렀을 때만 실행).

흐름:  prepare(코드 + 변수) → estimate(비용, Infracost) → plan(생성 예정 목록, tfplan 저장)
      → apply(저장된 tfplan 그대로 적용) → destroy(전부 삭제)
- apply는 반드시 plan에서 저장한 tfplan 파일로만 한다. 화면에서 본 계획과 실제 적용이 같도록.
- 상태 파일(terraform.tfstate)은 배포 폴더에 남는다. 이 폴더를 지우면 destroy를 할 수 없다.
"""
import json
import os
import re
import shutil
from pathlib import Path

from checks import _terraform_lock
from config import PLUGIN_CACHE_DIR
from runner import run
from terramind import _seed_files

APPLY_TIMEOUT = 3600  # RDS, EKS, Network Firewall은 생성에 10~20분 걸린다
VAR_FILE = "terraform.tfvars.json"
HOURS_PER_MONTH = 730


def _env() -> dict:
    env = dict(os.environ, TF_IN_AUTOMATION="1", TF_INPUT="0", NO_COLOR="1")
    env["TF_PLUGIN_CACHE_DIR"] = str(PLUGIN_CACHE_DIR)
    return env


def _tail(text: str, n: int = 2500) -> str:
    text = re.sub(r"\x1b\[[0-9;]*m", "", text or "").strip()
    return text[-n:]


def required_variables(code: str) -> list[dict]:
    """기본값이 없는 variable 블록 = 배포 전에 사용자가 값을 넣어야 하는 것."""
    out = []
    for m in re.finditer(r'variable\s+"([^"]+)"\s*\{', code):
        depth, i = 1, m.end()
        while i < len(code) and depth:
            depth += {"{": 1, "}": -1}.get(code[i], 0)
            i += 1
        body = code[m.end():i - 1]
        if re.search(r"^\s*default\s*=", body, re.M):
            continue
        desc = re.search(r'description\s*=\s*"([^"]*)"', body)
        typ = re.search(r"^\s*type\s*=\s*(.+)$", body, re.M)
        out.append({"name": m.group(1), "description": desc.group(1) if desc else "",
                    "type": typ.group(1).strip() if typ else "string"})
    return out


def prepare(code: str, deploy_dir: Path, values: dict) -> None:
    deploy_dir.mkdir(parents=True, exist_ok=True)
    (deploy_dir / "main.tf").write_text(code)
    _seed_files(deploy_dir)  # lambda.zip 같은 자리표시 파일
    parsed = {}
    for var in required_variables(code):
        raw = (values.get(var["name"]) or "").strip()
        if not raw:
            raise ValueError(f'변수 "{var["name"]}" 값을 입력하세요.')
        parsed[var["name"]] = json.loads(raw) if var["type"].startswith(("list", "map", "number", "bool")) else raw
    (deploy_dir / VAR_FILE).write_text(json.dumps(parsed, ensure_ascii=False, indent=2))


def parse_infracost(data: dict) -> dict:
    def num(v):
        try:
            return float(v)
        except (TypeError, ValueError):
            return 0.0
    resources = []
    for proj in data.get("projects") or []:
        for r in (proj.get("breakdown") or {}).get("resources") or []:
            resources.append({"name": r.get("name", ""), "monthly": num(r.get("monthlyCost")),
                              "usage_based": r.get("monthlyCost") is None})
    resources.sort(key=lambda r: r["monthly"], reverse=True)
    monthly = num(data.get("totalMonthlyCost"))
    return {"available": True, "currency": data.get("currency", "USD"), "monthly": round(monthly, 2),
            "hourly": round(monthly / HOURS_PER_MONTH, 4), "resources": resources[:15],
            "usage_based": sum(1 for r in resources if r["usage_based"])}


def estimate(deploy_dir: Path) -> dict:
    """Infracost로 월 예상 비용. AWS 자격증명은 필요 없고, Infracost 무료 API 키가 필요하다."""
    if shutil.which("infracost") is None:
        return {"available": False, "reason": "infracost CLI가 없습니다. 설치 후 `infracost auth login`으로 무료 키를 받으세요."}
    r = run(["infracost", "breakdown", "--path", ".", "--format", "json", "--no-color",
             "--terraform-var-file", VAR_FILE], cwd=str(deploy_dir), timeout=300, env=_env())
    if r.tool_error or r.returncode != 0:
        return {"available": False, "reason": _tail(r.tool_error or r.stderr or r.stdout, 600)}
    try:
        return parse_infracost(json.loads(r.stdout))
    except json.JSONDecodeError:
        return {"available": False, "reason": "Infracost 출력(JSON)을 읽지 못했습니다."}


def summarize_plan(plan_json: dict) -> dict:
    counts = {"create": 0, "update": 0, "delete": 0, "replace": 0}
    creates = []
    for rc in plan_json.get("resource_changes") or []:
        actions = rc.get("change", {}).get("actions", [])
        if actions == ["create"]:
            counts["create"] += 1
            creates.append(rc["address"])
        elif actions == ["update"]:
            counts["update"] += 1
        elif actions == ["delete"]:
            counts["delete"] += 1
        elif "create" in actions and "delete" in actions:
            counts["replace"] += 1
    return {"counts": counts, "creates": creates}


def plan(deploy_dir: Path) -> dict:
    """init → plan -out=tfplan → show -json. AWS 자격증명이 필요하다(aws configure)."""
    cwd = str(deploy_dir)
    with _terraform_lock:
        r = run(["terraform", "init", "-input=false", "-no-color"], cwd=cwd, timeout=600, env=_env())
    if r.tool_error or r.returncode != 0:
        return {"ok": False, "error": "terraform init 실패\n" + _tail(r.tool_error or r.stderr)}
    r = run(["terraform", "plan", "-input=false", "-no-color", f"-var-file={VAR_FILE}", "-out=tfplan"],
            cwd=cwd, timeout=900, env=_env())
    if r.tool_error or r.returncode != 0:
        err = _tail(r.tool_error or r.stderr)
        if "No valid credential sources" in err:
            err = "AWS 자격증명이 없습니다. Ubuntu에서 `aws configure`로 액세스 키를 등록한 뒤 다시 누르세요.\n\n" + err
        return {"ok": False, "error": "terraform plan 실패\n" + err}
    r = run(["terraform", "show", "-json", "tfplan"], cwd=cwd, timeout=300, env=_env())
    if r.tool_error or r.returncode != 0:
        return {"ok": False, "error": "terraform show 실패\n" + _tail(r.tool_error or r.stderr)}
    return {"ok": True, **summarize_plan(json.loads(r.stdout))}


def apply(deploy_dir: Path) -> dict:
    """plan에서 저장한 tfplan만 적용한다 (계획에 없던 변경은 일어나지 않는다)."""
    cwd = str(deploy_dir)
    if not (deploy_dir / "tfplan").exists():
        return {"ok": False, "error": "먼저 plan을 실행하세요."}
    r = run(["terraform", "apply", "-input=false", "-no-color", "tfplan"], cwd=cwd, timeout=APPLY_TIMEOUT, env=_env())
    (deploy_dir / "tfplan").unlink(missing_ok=True)  # 한 번 쓴 계획은 다시 쓰지 않는다
    if r.tool_error or r.returncode != 0:
        return {"ok": False, "error": "terraform apply 실패 (일부 리소스가 만들어졌을 수 있습니다. 삭제를 눌러 정리하세요)\n"
                + _tail(r.tool_error or r.stderr)}
    out = run(["terraform", "output", "-json"], cwd=cwd, timeout=120, env=_env())
    outputs = {}
    if out.returncode == 0:
        outputs = {k: v.get("value") for k, v in json.loads(out.stdout or "{}").items()}
    return {"ok": True, "outputs": outputs, "log": _tail(r.stdout, 1500)}


def destroy(deploy_dir: Path) -> dict:
    r = run(["terraform", "destroy", "-auto-approve", "-input=false", "-no-color", f"-var-file={VAR_FILE}"],
            cwd=str(deploy_dir), timeout=APPLY_TIMEOUT, env=_env())
    if r.tool_error or r.returncode != 0:
        return {"ok": False, "error": "terraform destroy 실패 (콘솔에서 남은 리소스를 확인하세요)\n" + _tail(r.tool_error or r.stderr)}
    return {"ok": True, "log": _tail(r.stdout, 1500)}
