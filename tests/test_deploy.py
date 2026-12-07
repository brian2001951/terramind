import json

import pytest

import app as webapp
import deploy

CODE = '''
variable "name" {
  description = "Resource name"
  type        = string
}

variable "tags" {
  type = list(string)
}

variable "region" {
  type    = string
  default = "ap-northeast-2"
}

resource "terraform_data" "x" {
  input = "${var.name}-${var.region}-${length(var.tags)}"
}

output "value" {
  value = terraform_data.x.output
}
'''


def test_required_variables_skip_defaults():
    names = [(v["name"], v["type"]) for v in deploy.required_variables(CODE)]
    assert names == [("name", "string"), ("tags", "list(string)")]
    assert deploy.required_variables(CODE)[0]["description"] == "Resource name"


def test_prepare_writes_tfvars_and_requires_values(tmp_path):
    with pytest.raises(ValueError):
        deploy.prepare(CODE, tmp_path, {"name": "web"})
    deploy.prepare(CODE, tmp_path, {"name": "web", "tags": '["a", "b"]'})
    assert json.loads((tmp_path / deploy.VAR_FILE).read_text()) == {"name": "web", "tags": ["a", "b"]}


def test_parse_infracost_totals_and_sorting():
    data = {"currency": "USD", "totalMonthlyCost": "73",
            "projects": [{"breakdown": {"resources": [
                {"name": "aws_nat_gateway.a", "monthlyCost": "43.8"},
                {"name": "aws_instance.b", "monthlyCost": "29.2"},
                {"name": "aws_s3_bucket.c", "monthlyCost": None},
            ]}}]}
    c = deploy.parse_infracost(data)
    assert c["monthly"] == 73.0 and c["hourly"] == round(73 / 730, 4)
    assert [r["name"] for r in c["resources"]][:2] == ["aws_nat_gateway.a", "aws_instance.b"]
    assert c["usage_based"] == 1


def test_summarize_plan_counts():
    plan = {"resource_changes": [
        {"address": "a.x", "change": {"actions": ["create"]}},
        {"address": "a.y", "change": {"actions": ["delete", "create"]}},
        {"address": "a.z", "change": {"actions": ["no-op"]}},
    ]}
    s = deploy.summarize_plan(plan)
    assert s["counts"] == {"create": 1, "update": 0, "delete": 0, "replace": 1}
    assert s["creates"] == ["a.x"]


def test_plan_apply_destroy_for_real(tmp_path):
    """클라우드 없이 도는 terraform_data로 실제 plan → apply → destroy 흐름을 확인한다."""
    deploy.prepare(CODE, tmp_path, {"name": "web", "tags": '["a"]'})
    p = deploy.plan(tmp_path)
    assert p["ok"], p.get("error")
    assert p["counts"]["create"] == 1 and (tmp_path / "tfplan").exists()
    a = deploy.apply(tmp_path)
    assert a["ok"], a.get("error")
    assert a["outputs"] == {"value": "web-ap-northeast-2-1"}
    assert not (tmp_path / "tfplan").exists()          # 한 번 쓴 계획은 지운다
    assert deploy.apply(tmp_path)["ok"] is False       # plan 없이 다시 apply 불가
    d = deploy.destroy(tmp_path)
    assert d["ok"], d.get("error")
    state = json.loads((tmp_path / "terraform.tfstate").read_text())
    assert state["resources"] == []


def _job_with_deploy(status="idle", touched=False):
    job = webapp._new_job("req", 0)
    job["status"] = "done"
    job["final"] = {"code": CODE}
    job["deploy"] = {"status": status, "vars": deploy.required_variables(CODE), "touched_aws": touched,
                     "cost": None, "plan": None, "outputs": None, "log": None, "error": None}
    return job


def test_apply_requires_typed_confirmation_and_planned_state():
    client = webapp.app.test_client()
    job = _job_with_deploy("planned")
    r = client.post(f"/api/jobs/{job['id']}/deploy/apply", json={"confirm": "yes"})
    assert r.status_code == 400
    job2 = _job_with_deploy("idle")
    r = client.post(f"/api/jobs/{job2['id']}/deploy/apply", json={"confirm": "apply"})
    assert r.status_code == 409


def test_destroy_refused_when_nothing_applied():
    client = webapp.app.test_client()
    job = _job_with_deploy("planned", touched=False)
    r = client.post(f"/api/jobs/{job['id']}/deploy/destroy", json={"confirm": "destroy"})
    assert r.status_code == 409


def test_deploy_refused_for_failed_results():
    client = webapp.app.test_client()
    job = webapp._new_job("req", 0)
    r = client.post(f"/api/jobs/{job['id']}/deploy/plan", json={})
    assert r.status_code == 400
