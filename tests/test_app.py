"""웹 화면 API 테스트. 실제 LLM·도구 대신 가짜 run_terramind를 끼워 넣는다."""
import time

import pytest

import app as webapp


def fake_run(requirement, max_fix, out_dir, on_progress=None, llm_client=None):
    on_progress({"type": "phase", "phase": "generate", "attempt": 0})
    record = {"attempt": 0, "status": "pass", "stage": None, "suppressions_removed": 0,
              "input_tokens": 10, "output_tokens": 20,
              "results": [{"tool": "init", "status": "pass", "detail": "", "issues": []}]}
    on_progress({"type": "attempt", "record": record, "code": 'resource "x" "y" {}\n'})
    return {"final_status": "pass", "final_stage": None, "fix_rounds": 0,
            "input_tokens": 10, "output_tokens": 20, "seconds": 0.1}


@pytest.fixture
def client(monkeypatch, tmp_path):
    monkeypatch.setattr(webapp, "run_terramind", fake_run)
    monkeypatch.setattr(webapp, "RUNS_DIR", tmp_path)
    return webapp.app.test_client()


def wait_done(client, job_id):
    for _ in range(50):
        job = client.get(f"/api/jobs/{job_id}").get_json()
        if job["status"] != "running":
            return job
        time.sleep(0.05)
    raise AssertionError("job did not finish")


def test_index_page(client):
    assert "TerraMind" in client.get("/").get_data(as_text=True)


def test_empty_requirement_rejected(client):
    assert client.post("/api/run", json={"requirement": "  "}).status_code == 400


def test_run_and_download(client):
    job_id = client.post("/api/run", json={"requirement": "vpc", "max_fix": 3}).get_json()["job_id"]
    job = wait_done(client, job_id)
    assert job["status"] == "done"
    assert job["final"]["status"] == "pass"
    assert job["attempts"][0]["tokens"] == 30
    dl = client.get(f"/api/jobs/{job_id}/main.tf")
    assert dl.status_code == 200 and "resource" in dl.get_data(as_text=True)


def test_unknown_job_is_404(client):
    assert client.get("/api/jobs/nope").status_code == 404
