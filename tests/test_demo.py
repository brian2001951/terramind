"""데모 모드 테스트: 기록 고르기, 회차 순서대로 재생, 웹 API에서 목록 밖 요구사항 거절."""
import json

import pytest

import app as webapp
import demo


@pytest.fixture
def recorded(tmp_path, monkeypatch):
    results = tmp_path / "results"
    run = results / "x01" / "loop_0"
    run.mkdir(parents=True)
    attempts = [{"input_tokens": 1, "output_tokens": 2}, {"input_tokens": 3, "output_tokens": 4}]
    (run / "report.json").write_text(json.dumps({"attempts": attempts}))
    (run / "attempt_0.tf").write_text("first\n")
    (run / "attempt_1.tf").write_text("second\n")
    req = tmp_path / "requirements.jsonl"
    req.write_text(json.dumps({"id": "x01", "level": "easy", "requirement": "make a vpc"}) + "\n")
    monkeypatch.setattr(demo, "RESULTS", results)
    monkeypatch.setattr(demo, "REQUIREMENTS", req)
    monkeypatch.setattr(demo, "SCENARIO_LIST", tmp_path / "none.jsonl")
    return run


def test_recorded_requirements_lists_only_runs_with_reports(recorded):
    assert [i["id"] for i in demo.recorded_requirements()] == ["x01"]


def test_pick_run_matches_requirement_and_mode(recorded):
    assert demo.pick_run("make a vpc", max_fix=3) == recorded
    assert demo.pick_run("make a vpc", max_fix=0) == recorded  # single 기록이 없으면 loop 기록으로 대신
    assert demo.pick_run("something else", max_fix=3) is None


def test_replay_returns_attempts_in_order_then_repeats_last(recorded):
    r = demo.ReplayLLM(recorded)
    assert r.available_fixes == 1
    assert r.generate("q").code == "first\n"
    second = r.fix("q", "first\n", "fb")
    assert (second.code, second.input_tokens) == ("second\n", 3)
    assert r.fix("q", "second\n", "fb").code == "second\n"


def test_app_rejects_demo_requirement_outside_list(recorded):
    client = webapp.app.test_client()
    res = client.post("/api/run", json={"requirement": "not recorded", "demo": True})
    assert res.status_code == 400


def test_scenarios_listed_after_eval_items_with_title(recorded, tmp_path, monkeypatch):
    scen = tmp_path / "scen"
    run = scen / "n01" / "loop_0"
    run.mkdir(parents=True)
    (run / "report.json").write_text(json.dumps({"model": "author-x", "attempts": [{"input_tokens": 0, "output_tokens": 0}]}))
    (run / "attempt_0.tf").write_text("only\n")
    lst = tmp_path / "scen.jsonl"
    lst.write_text(json.dumps({"id": "n01", "level": "nhn", "title": "3-Tier", "requirement": "three tier"}) + "\n")
    monkeypatch.setattr(demo, "SCENARIOS", scen)
    monkeypatch.setattr(demo, "SCENARIO_LIST", lst)
    assert [i["id"] for i in demo.recorded_requirements()] == ["x01", "n01"]
    assert demo.pick_run("three tier", max_fix=3) == run
    assert demo.ReplayLLM(run).model == "author-x"
