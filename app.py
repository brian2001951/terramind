"""TerraMind 웹 화면: 요구사항을 입력하면 생성 → 검사 → 수정 루프를 돌리고 결과 코드를 보여준다.

실행:  python app.py   →  브라우저에서 http://localhost:5000
작업은 백그라운드 스레드에서 돌고, 화면은 1초마다 진행 상황을 물어본다(폴링).
"""
import os
import threading
import traceback
import uuid
from datetime import datetime
from pathlib import Path

from flask import Flask, Response, abort, jsonify, render_template, request

import config
import demo
import deploy
from terramind import run_terramind

app = Flask(__name__)
RUNS_DIR = Path("runs")
MAX_REQUIREMENT_CHARS = 2000

_jobs: dict[str, dict] = {}
_lock = threading.Lock()


def _new_job(requirement: str, max_fix: int, demo_mode: bool = False) -> dict:
    job_id = uuid.uuid4().hex[:8]
    out_dir = RUNS_DIR / f"web-{datetime.now().strftime('%Y%m%d-%H%M%S')}-{job_id}"
    job = {
        "id": job_id, "requirement": requirement, "max_fix": max_fix, "out_dir": str(out_dir),
        "demo": demo_mode, "replay_from": None, "replay_model": None,
        "status": "running", "phase": "generate", "phase_attempt": 0,
        "attempts": [], "final": None, "error": None,
        "deploy": None,  # 검증 통과 후에만 채워진다 (AWS 배포 단계)
    }
    with _lock:
        _jobs[job_id] = job
    return job


def _on_progress(job: dict, event: dict) -> None:
    with _lock:
        if event["type"] == "phase":
            job["phase"], job["phase_attempt"] = event["phase"], event["attempt"]
        elif event["type"] == "attempt":
            rec = event["record"]
            job["attempts"].append({
                "attempt": rec["attempt"],
                "status": rec["status"],
                "stage": rec["stage"],
                "suppressions_removed": rec["suppressions_removed"],
                "tokens": rec["input_tokens"] + rec["output_tokens"],
                "tools": [{"tool": r["tool"], "status": r["status"], "detail": r["detail"],
                           "issues": r["issues"]} for r in rec["results"]],
                "code": event["code"],
            })


def _worker(job: dict) -> None:
    try:
        client, max_fix = None, job["max_fix"]
        if job["demo"]:  # LLM 대신 평가 때 기록된 응답을 재생하고, 검증은 지금 실제로 돌린다
            run_dir = demo.pick_run(job["requirement"], max_fix)
            if run_dir is None:
                raise ValueError("데모 모드에서는 평가셋 목록에 있는 요구사항만 실행할 수 있습니다.")
            client = demo.ReplayLLM(run_dir)
            max_fix = min(max_fix, client.available_fixes)
            with _lock:
                job["replay_from"] = str(run_dir)
                job["replay_model"] = client.model
        report = run_terramind(job["requirement"], max_fix, Path(job["out_dir"]),
                               on_progress=lambda e: _on_progress(job, e), llm_client=client)
        with _lock:
            job["final"] = {
                "status": report["final_status"], "stage": report["final_stage"],
                "fix_rounds": report["fix_rounds"],
                "tokens": report["input_tokens"] + report["output_tokens"],
                "seconds": report["seconds"],
                "code": job["attempts"][-1]["code"] if job["attempts"] else "",
                "report_path": str(Path(job["out_dir"]) / "report.json"),
            }
            job["status"] = "done"
            if report["final_status"] == "pass":
                job["deploy"] = {"status": "idle", "vars": deploy.required_variables(job["final"]["code"]),
                                 "touched_aws": False, "cost": None, "plan": None, "outputs": None,
                                 "log": None, "error": None}
    except Exception as exc:  # 화면에 원인을 보여주고, 서버 로그에는 전체 스택을 남긴다
        traceback.print_exc()
        with _lock:
            job["status"], job["error"] = "error", f"{type(exc).__name__}: {exc}"


@app.get("/")
def index():
    return render_template("index.html", model=config.MODEL, max_fix=config.MAX_FIX_ITERS,
                           has_key=bool(os.environ.get("ANTHROPIC_API_KEY")),
                           demo_items=demo.recorded_requirements())


@app.post("/api/run")
def api_run():
    body = request.get_json(silent=True) or {}
    requirement = (body.get("requirement") or "").strip()
    if not requirement:
        return jsonify(error="요구사항을 입력하세요."), 400
    if len(requirement) > MAX_REQUIREMENT_CHARS:
        return jsonify(error=f"요구사항은 {MAX_REQUIREMENT_CHARS}자 이하로 입력하세요."), 400
    try:
        max_fix = int(body.get("max_fix", config.MAX_FIX_ITERS))
    except (TypeError, ValueError):
        return jsonify(error="max_fix는 숫자여야 합니다."), 400
    max_fix = max(0, min(max_fix, 5))
    demo_mode = bool(body.get("demo"))
    if demo_mode and demo.pick_run(requirement, max_fix) is None:
        return jsonify(error="데모 모드에서는 평가셋 목록에서 요구사항을 골라야 합니다."), 400

    job = _new_job(requirement, max_fix, demo_mode)
    threading.Thread(target=_worker, args=(job,), daemon=True).start()
    return jsonify(job_id=job["id"])


@app.get("/api/jobs/<job_id>")
def api_job(job_id: str):
    with _lock:
        job = _jobs.get(job_id)
        if job is None:
            abort(404)
        return jsonify(job)


# ---------------- AWS 배포 (사용자가 버튼을 눌렀을 때만) ----------------
_DEPLOY_ALLOWED = {
    "plan": {"idle", "planned", "error", "destroyed"},
    "apply": {"planned"},
    "destroy": {"applied", "error", "planned"},
}


def _deploy_worker(job: dict, action: str, values: dict) -> None:
    d = job["deploy"]
    deploy_dir = Path(job["out_dir"]) / "deploy"
    try:
        if action == "plan":
            deploy.prepare(job["final"]["code"], deploy_dir, values)
            cost = deploy.estimate(deploy_dir)
            with _lock:
                d["cost"] = cost
            res = deploy.plan(deploy_dir)
            with _lock:
                d["plan"] = res if res["ok"] else None
                d["status"], d["error"] = ("planned", None) if res["ok"] else ("error", res["error"])
        elif action == "apply":
            with _lock:
                d["touched_aws"] = True
            res = deploy.apply(deploy_dir)
            with _lock:
                d["status"] = "applied" if res["ok"] else "error"
                d["outputs"], d["log"], d["error"] = res.get("outputs"), res.get("log"), res.get("error")
        elif action == "destroy":
            res = deploy.destroy(deploy_dir)
            with _lock:
                d["status"] = "destroyed" if res["ok"] else "error"
                d["log"], d["error"] = res.get("log"), res.get("error")
                if res["ok"]:
                    d["touched_aws"], d["outputs"], d["plan"] = False, None, None
    except Exception as exc:
        traceback.print_exc()
        with _lock:
            d["status"], d["error"] = "error", f"{type(exc).__name__}: {exc}"


@app.post("/api/jobs/<job_id>/deploy/<action>")
def api_deploy(job_id: str, action: str):
    if action not in _DEPLOY_ALLOWED:
        abort(404)
    body = request.get_json(silent=True) or {}
    with _lock:
        job = _jobs.get(job_id)
        if job is None or not job.get("deploy"):
            return jsonify(error="검증을 통과한 결과만 배포할 수 있습니다."), 400
        d = job["deploy"]
        if action in ("apply", "destroy") and body.get("confirm") != action:
            return jsonify(error=f'확인란에 "{action}"을 정확히 입력해야 실행됩니다.'), 400
        if d["status"] not in _DEPLOY_ALLOWED[action]:
            return jsonify(error=f"지금 상태({d['status']})에서는 {action}을 할 수 없습니다."), 409
        if action == "destroy" and not d["touched_aws"]:
            return jsonify(error="아직 AWS에 적용한 적이 없습니다."), 409
        d["status"], d["error"] = {"plan": "planning", "apply": "applying", "destroy": "destroying"}[action], None
    threading.Thread(target=_deploy_worker, args=(job, action, body.get("vars") or {}), daemon=True).start()
    return jsonify(ok=True)


@app.get("/api/jobs/<job_id>/main.tf")
def api_download(job_id: str):
    with _lock:
        job = _jobs.get(job_id)
        if job is None or not job["final"]:
            abort(404)
        code = job["final"]["code"]
    return Response(code, mimetype="text/plain",
                    headers={"Content-Disposition": "attachment; filename=main.tf"})


if __name__ == "__main__":
    from dotenv import load_dotenv
    load_dotenv()
    if not os.environ.get("ANTHROPIC_API_KEY"):
        print("경고: ANTHROPIC_API_KEY가 없습니다. .env에 키를 넣어야 생성이 동작합니다.")
    print("TerraMind 웹 화면: http://localhost:5000")
    app.run(host="127.0.0.1", port=5000, debug=False, threaded=True)
