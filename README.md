# TerraMind

LLM이 Terraform 코드를 만들고, **결정적 검증 도구**(terraform validate, tflint, checkov)가 판정하며, 실패하면 LLM이 피드백을 받아 고치는 자동 검증 루프 도구.

> 생성은 AI가, 판정은 재현 가능한 도구가. AI에게 자기 코드를 채점하게 하지 않는다.

![웹 화면](docs/screenshot.png)

## 동작 흐름
```
요구사항 → [llm.generate] → main.tf → [pipeline] init → validate → tflint → checkov
                                          │
                     PASS ✅ ◀────────────┤
                     TOOL_ERROR ⛔ ◀──────┤  (도구 고장: LLM이 고칠 수 없으므로 중단)
                     FAIL → [feedback] → [llm.fix] → main.tf → 다시 검사 (최대 3회)
```

## 결과 보고서
설계 이유, 평가 방법과 분석, 트러블슈팅, 한계와 향후 과제, 개발 과정: [docs/TerraMind_결과보고서.pdf](docs/TerraMind_결과보고서.pdf)

## 평가 결과
요구사항 30개(쉬움·보통·어려움 각 10개)를 수정 없이 한 번 생성(single)과 검증 루프(loop)로 각각 3회씩, 총 180회 실행했다. 자세한 표는 [eval/results/summary.md](eval/results/summary.md).

![난이도별 통과율](eval/results/pass_rate.png)

| 난이도 | 한 번 생성 (single) | 검증 루프 (loop) | 차이 |
|---|---|---|---|
| 쉬움 | 60% (18/30) | 100% (30/30) | +40%p |
| 보통 | 33% (10/30) | 93% (28/30) | +60%p |
| 어려움 | 13% (4/30) | 70% (21/30) | +57%p |
| **전체** | **36% (32/90)** | **88% (79/90)** | **+52%p** |

- 첫 시도에서 멈춘 단계: checkov(보안) 54%, tflint 7%, validate 1%, 통과 38%. **LLM 단독 생성의 주된 실패는 문법이 아니라 보안 설정**이었다.
- loop에서 첫 시도 실패 53건 중 42건(79%)을 스스로 고쳐 통과. 어려운 구성은 28건 중 19건(68%).
- 비용: 실행당 평균 single $0.0012, loop $0.0048 (Haiku 5.5 공개 가격 × 실측 토큰). loop는 약 4배 비싸지만 실행당 0.5센트 미만.
- 도구 오류(TOOL_ERROR) 0건, LLM이 검사 무력화 주석을 넣은 경우 0건.
- 180회 중 162회는 Terraform 1.13.4 / checkov 3.4.5, 나머지 18회는 Terraform 1.17.2 / checkov 3.4.4 환경에서 실행(판정 코드·보류 규칙 동일).

## 사용 방법
### 웹 화면
```bash
python app.py        # http://localhost:5000
```
요구사항을 입력하면 시도별 검사 결과(단계별 통과·실패, 걸린 규칙)와 최종 `main.tf`가 나온다. 코드 복사·다운로드 가능.

Windows에서는 `TerraMind.bat`을 더블클릭하면 WSL(Ubuntu) 안에서 서버가 켜지고 브라우저가 열린다. 배치 파일 안의 경로(`/home/min/terramind/terramind`)는 저장소를 둔 위치에 맞게 바꾼다.

### 데모 모드 (API 크레딧 없이)
화면의 "데모 모드"를 체크하면 목록에서 고른 요구사항에 대해, LLM 응답은 기록을 재생하고 검사(init·validate·tflint·checkov)는 실제로 실행한다.
- 평가셋 29개: `eval/results`의 Haiku 5.5 응답 기록
- NHN Cloud 참고 아키텍처 36개를 AWS로 옮긴 시나리오: `demo/scenarios` (코드는 Claude Opus 5.5 작성, 평가 통계에는 미포함)

### AWS 배포 (선택)
검증을 통과한 결과에만 "AWS 배포" 칸이 생긴다. ① Infracost 비용 추정 + `terraform plan`(아무것도 만들지 않음) → ② 확인란에 `apply`를 입력해야 실행되는 apply(저장된 plan 파일만 적용) → ③ `destroy`. `aws configure`로 자격증명이 설정돼 있어야 하며, 실제 요금이 발생한다.

### 명령줄
```bash
python terramind.py "서울 리전에 VPC와 퍼블릭 서브넷 1개"
python terramind.py "..." --max-fix 0      # 수정 없이 한 번 (베이스라인)
python pipeline.py fixtures/good           # LLM 없이 검사만
```
결과: `runs/<시각>/` 아래 회차별 코드(`attempt_N.tf`), LLM 원본 응답, `report.json`, 최종 `work/main.tf`.

### 평가
```bash
python eval.py --repeats 3 --workers 3     # 중단돼도 같은 명령으로 이어서 실행
python summarize_results.py                # eval/results/summary.md 생성
```

### 테스트
```bash
python -m pytest -q
```

## 설치 (WSL Ubuntu)
필요 도구: Terraform, tflint(+ AWS ruleset 0.45.0), checkov
```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env   # ANTHROPIC_API_KEY 입력
```

## 파일 구조
| 파일 | 역할 |
|---|---|
| `config.py` | 모델, 반복 횟수, tflint 설정, 보류한 checkov 규칙과 이유 |
| `runner.py` | 명령 하나 실행 → 종료 코드·stdout·stderr. 도구 실행 불가면 `tool_error` |
| `checks.py` | 도구별 실행 + JSON 해석 + PASS/FAIL/TOOL_ERROR 판정 |
| `pipeline.py` | 검사 순서 정의, 처음 실패한 단계에서 멈춤 |
| `feedback.py` | 검사 결과를 LLM용 짧은 텍스트로 변환 |
| `llm.py` | 생성·수정 요청, 코드 블록 추출, 검사 무력화 주석 제거 |
| `terramind.py` | 루프 + 리포트. 명령줄 진입점 |
| `app.py`, `templates/` | 웹 화면 (Flask). 백그라운드 실행 + 진행 상황 폴링 |
| `demo.py`, `demo/`, `demo_record.py` | 데모 모드(기록 재생), NHN 시나리오 36개, 시나리오 기록 도구 |
| `deploy.py` | 비용 추정(Infracost), plan, apply, destroy |
| `TerraMind.bat` | Windows 더블클릭 실행 |
| `eval.py`, `summarize_results.py` | single vs loop 비교 실험과 결과 정리 |
| `tests/` | 판정 단위 테스트(저장된 실제 출력), 샘플 통합 테스트, 가짜 LLM 루프 테스트, 웹 API 테스트 |

## 판정 규칙 (도구를 직접 실행해 측정한 값 기반)
| 도구 | 판정 |
|---|---|
| init | 실패해도 validate를 먼저 돌려 문법 오류면 줄 번호 포함 진단을 얻음 |
| validate | JSON `valid` 값 |
| tflint | 이슈가 있으면 FAIL. 위치 없는 error는 도구 문제(TOOL_ERROR) |
| checkov | **종료 코드를 믿지 않음.** `parsing_errors > 0` 또는 `resource_count == 0`이면 TOOL_ERROR, `failed > 0`이면 FAIL |

checkov는 파일이 깨져 아무것도 검사하지 못해도 종료 코드 0, `failed: 0`을 돌려준다(실측). 종료 코드만 보면 깨진 코드를 "보안 통과"로 판정하게 된다.

## 설계 결정
- **검사 순서 validate → tflint → checkov**: 구조가 깨진 블록을 checkov는 조용히 무시한다.
- **검사 무력화 차단**: LLM이 `#checkov:skip` 같은 주석을 넣어 통과하려 하면 제거하고 횟수를 남긴다.
- **보류 규칙 명시**: 비용·추가 인프라, 요구사항과 충돌, 연쇄 오탐, 오탐 네 기준으로 보류한 checkov 규칙을 `config.CHECKOV_SKIP`에 이유와 함께 둔다. 두 모드에 똑같이 적용한다.
- **init·validate 직렬화**: 병렬 실행 시 provider 캐시의 같은 실행 파일을 동시에 건드려 `text file busy`로 실패하는 것을 사전 실행에서 확인하고 잠금을 걸었다.
- **출력 토큰 상한 16000**: 4096일 때 큰 구성의 코드가 중간에 잘리는 것을 확인했다.

## 한계
- 정적 검증만 한다. `plan`/`apply`는 하지 않는다. AWS에 아무것도 만들지 않는다.
- 검증 통과 ≠ 요구사항 충족. 예: "퍼블릭 서브넷" 요구에 LLM이 보안 규칙을 맞추려고 공인 IP 자동 할당을 끈 사례(보류 규칙 추가 전), 서브넷 CIDR이 VPC 범위 밖이어도 세 도구 모두 통과(실측).
- 결과는 보류한 규칙 목록에 따라 달라진다.
- init 실패가 네트워크 문제여도 FAIL로 분류되어 LLM에게 넘어갈 수 있다.
