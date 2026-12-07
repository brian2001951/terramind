"""LLM 호출: 요구사항 → 코드 생성, 검사 피드백 → 코드 수정.

LLM은 코드를 만들고 고치기만 한다. 통과 여부 판정은 하지 않는다 (판정은 checks.py의 도구가 한다).
"""
import re
from dataclasses import dataclass

import anthropic

import config

SYSTEM_PROMPT = """You are an expert in Terraform for AWS.
Return ONLY one complete main.tf inside a single ```hcl code block. No explanations.
Rules:
- Include a terraform block with required_version = ">= 1.5.0" and the hashicorp/aws provider pinned to "~> 5.0".
- Use provider "aws" with region "ap-northeast-2" unless the requirement says otherwise.
- Do not use modules or remote backends. Everything goes in this single file.
- Follow AWS security best practices (encryption at rest, IMDSv2, least-privilege security groups).
- Never add checkov:skip or tflint-ignore comments."""


@dataclass
class LLMReply:
    code: str
    input_tokens: int
    output_tokens: int
    raw: str = ""          # 추출 전 원본 응답 (디버깅용)
    stop_reason: str = ""  # max_tokens면 응답이 잘린 것


_client = None


def _get_client() -> anthropic.Anthropic:
    global _client
    if _client is None:
        _client = anthropic.Anthropic()  # ANTHROPIC_API_KEY 환경 변수를 읽는다
    return _client


def extract_hcl(text: str) -> str:
    m = re.search(r"```(?:hcl|terraform|tf)?[ \t]*\n(.*?)```", text, re.DOTALL)
    if m:
        return m.group(1).strip() + "\n"
    # 닫는 ``` 없이 끝난 응답: 여는 줄과 남은 ``` 표시만 걷어낸다
    lines = [ln for ln in text.strip().splitlines() if not ln.strip().startswith("```")]
    return "\n".join(lines).strip() + "\n"


def remove_suppressions(code: str) -> tuple[str, int]:
    """LLM이 검사를 '끄는' 주석을 넣어 통과하려는 것을 막는다. 지운 줄 수를 함께 돌려준다."""
    pattern = re.compile(r"^\s*(#|//).*(checkov:skip|tflint-ignore)", re.IGNORECASE)
    kept, removed = [], 0
    for line in code.splitlines():
        if pattern.search(line):
            removed += 1
        else:
            kept.append(line)
    return "\n".join(kept) + "\n", removed


def _ask(user_content: str) -> LLMReply:
    resp = _get_client().messages.create(
        model=config.MODEL,
        max_tokens=config.MAX_TOKENS,
        system=SYSTEM_PROMPT,
        messages=[{"role": "user", "content": user_content}],
    )
    text = "".join(block.text for block in resp.content if block.type == "text")
    return LLMReply(extract_hcl(text), resp.usage.input_tokens, resp.usage.output_tokens,
                    raw=text, stop_reason=resp.stop_reason or "")


def generate(requirement: str) -> LLMReply:
    return _ask(f"Requirement:\n{requirement}")


def fix(requirement: str, code: str, feedback: str) -> LLMReply:
    return _ask(
        f"Requirement:\n{requirement}\n\n"
        f"Current main.tf:\n```hcl\n{code}```\n\n"
        f"Validation feedback:\n{feedback}\n\n"
        "Fix the code so it passes. Keep everything that already works."
    )
