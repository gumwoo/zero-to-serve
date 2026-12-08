# ADR-0001: 서빙 최상단은 KServe `LLMInferenceService`와 llm-d로 한다

- 상태: 채택
- 날짜: 2026-12-07
- 결정 근거의 성격: 문서 근거만 (결정한 뒤 kind에 설치해 동작을 확인했다)
- 관련 실험: `results/2026-12-08-epp-scrape-30s/`, `results/2026-12-08-epp-scrape-5s/`, `results/2026-12-08-startupprobe-1s/`
- 관련: [ADR-0002](0002-hold-requests-in-epp-queue-at-zero.md), [TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md)

## 1. 문제와 제약

이 저장소는 쓰지 않는 LLM 엔드포인트를 0개로 줄였다가 요청이 오면 다시 띄우는 멀티테넌트 추론 플랫폼을 오픈소스 조합으로 만든다. 그 맨 위에 둘 층을 정해야 했다. 이 층은 세 가지를 맡아야 한다.

- 사용자가 모델 이름으로 엔드포인트를 선언하면 Deployment, 라우팅, 스케일링 객체를 만들어 주는 API
- LLM 부하(큐 길이, KV 캐시)를 보고 요청을 나누는 라우팅
- 0개까지 줄이는 자동 확장과, 테넌트별 쿼터(Kueue)를 붙일 자리

제약은 다음과 같다.

- 개발 PC에는 GPU가 없다(i5-14400F, RAM 15.8GB). 제어 경로는 kind 단일 노드와 llm-d-inference-sim으로 검증하고, 실제 GPU(노트북 RTX 4070 8GB)는 나중에 붙인다.
- 직접 만든 컨트롤러보다 upstream 프로젝트를 조합하는 것이 목표다. upstream에 빈 곳이 있으면 재현해서 보고하거나 기여하는 경로가 열려 있어야 한다.

## 2. 검토한 대안

2026-12-07에 각 저장소의 이슈와 PR을 `gh api`로 확인한 상태 기준이다.

| 대안 | 장점 | 단점 | 운영 복잡도 |
|---|---|---|---|
| KServe `LLMInferenceService` + llm-d | 모델 선언 API, llm-d EPP 라우팅, KEDA로 0까지 축소가 한 조합 안에 있다. KServe의 LLM 경로가 llm-d 위에 올라가므로 둘을 함께 쓴다 | `LLMInferenceService`는 v1alpha2이고 v1beta1 전환(kserve/kserve#5922)에서 깨지는 변경이 예정돼 있다. Kueue 연동(#6191, #6192, #6753)은 아직 머지되지 않았다 | 중간. 프리셋(`LLMInferenceServiceConfig`)이 많은 것을 대신 만든다 |
| llm-d 단독 | 라우팅과 flow control을 직접 다룬다. 의존성이 하나 적다 | "모델 이름 → 엔드포인트" API와 스케일링 객체를 직접 만들어야 한다 | 높음 |
| AIBrix | 게이트웨이, 오토스케일러, LoRA 관리를 함께 제공한다 | 0개일 때 게이트웨이 처리 이슈(vllm-project/aibrix#476)가 2024-12부터 열려 있다 | 중간 |
| NVIDIA Dynamo | P/D 분리와 KV 캐시 라우팅이 강하다 | 0까지 축소 관련 버그가 열려 있다(ai-dynamo/dynamo#10753, #16547). 이 저장소의 GPU 1장 환경에서는 강점을 확인하기 어렵다 | 높음 |
| Kthena | 0까지 축소와 토큰 rate limit이 내장돼 있다 | Volcano 생태계라서 쿼터 층이 Kueue와 겹친다 | 중간 |

## 3. 결정과 trade-off

KServe `LLMInferenceService`를 API 층으로, llm-d를 라우팅 층으로 쓴다. 옆에 KEDA(0까지 축소)와 Kueue(쿼터)를 둔다.

고른 이유는 0까지 축소, 라우팅, 쿼터를 붙일 자리가 모두 이 조합 안에 있고, 빠진 부분이 upstream에서 진행 중이라는 점이다. KServe e2e에도 GPU 없이 단일 노드에서 sim으로 0 축소를 검증하는 테스트(`test_llm_autoscaling_direct_keda_scale_to_zero`)가 있어서, 이 PC에서 같은 경로를 재현할 수 있다.

포기하는 것은 다음과 같다.

- API 안정성. v1alpha2라서 v1beta1으로 올라갈 때 `manifests/`를 고쳐야 한다.
- Kueue 연동. 지금은 쿼터 객체(`manifests/30-kueue-tenant-a.yaml`)만 올려 두었고 `LLMInferenceService`와는 연결하지 않았다. KServe에 `spec.suspend`가 들어오기 전에는 Kueue가 추론 워크로드를 막거나 들이는 실험을 할 수 없다.
- 0개 근처 동작의 안정성. EPP 큐에서 기다리는 동안 풀이 0개로 줄면, 그 요청이 503(EvictedNoEndpoints) 대신 429(EvictedTTL)로 예정보다 일찍 버려지는 버그(llm-d/llm-d-router#4626)가 열려 있다. 이 버그가 다루는 `NoEndpointRequestTTL`은 KServe v0.21.0에 묶인 EPP v0.10.0에는 없는 설정이다.

되돌리는 방법: 이 저장소는 실험용이라 운영 롤백은 다루지 않는다. 스택을 바꾸면 `manifests/`의 `LLMInferenceService` 정의와 측정 스크립트의 경로(`/<namespace>/<name>/v1/completions`)를 다시 써야 한다.

알아채는 방법: KServe가 0개일 때도 `Ready=True`를 보고하므로 `LLMInferenceService` 상태로는 깨우기 실패를 알 수 없다. 측정 스크립트처럼 실제 요청의 응답 코드와 Deployment replica 수를 같이 본다.

## 4. 본인 구현 범위

- upstream에 맡긴 것: KServe 컨트롤러와 프리셋, llm-d EPP, KEDA, Prometheus, Kueue, Envoy Gateway. 설치는 KServe v0.21.0이 제공하는 스크립트를 그대로 썼다.
- 직접 만든 것: kind에서 설치 스크립트를 돌리는 절차(`scripts/run.sh`), 두 가지 깨우기 구성(`manifests/10-*`, `manifests/20-*`), EPP 수집 설정(`manifests/prometheus/`), 측정 스크립트(`scripts/wake_test.py`, `scripts/compare.sh`, `scripts/measure.py`, `scripts/probe_bench.sh`).

## 5. 검증 결과

조건: kind v0.33.0, Kubernetes v1.37.0 단일 노드, KServe v0.21.0, llm-d-router EPP v0.10.0, KEDA 2.20.2, Kueue v0.21.0, llm-d-inference-sim(`facebook/opt-125m`).

- 이 PC의 Docker VM(7.65GiB)에 전체 스택이 올라갔다. 메모리 측정은 README의 "RAM 16GB PC에서 이 구성이 도는가" 절에 있다. 측정 출력은 파일로 남기지 못했다.
- 두 테넌트에 `LLMInferenceService`를 하나씩 올리고, KEDA로 0개에서 1개로 깨워 첫 200을 받는 것을 조건마다 3회씩 확인했다. 수치는 [ADR-0002](0002-hold-requests-in-epp-queue-at-zero.md)에 있다.
- 설치와 측정 중에 upstream 문제 다섯 가지를 재현했다. README의 "하다가 걸린 upstream 문제" 절과 [TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md)에 있다.

검증하지 못한 것:

- 실제 GPU에서 vLLM으로 띄우는 경로. 노트북의 WSL2 GPU가 Kubernetes Pod에 붙는지 아직 확인하지 않았다.
- LoRA 어댑터 경로.
- Kueue로 테넌트 쿼터를 거는 경로(KServe 연동이 없어서 시험할 수 없다).

## 6. 재검토 조건

- KServe v1beta1 전환에서 `LLMInferenceService`의 스케일링이나 라우터 필드가 크게 바뀌는 경우
- Kueue 연동(#6191, #6192, #6753)이 닫히거나 방향이 바뀌어, KServe 위에서 쿼터를 걸 길이 없어지는 경우
- 노트북 GPU에서 KServe 프리셋이 요구하는 자원(EPP 요청량 등) 때문에 vLLM을 올릴 수 없는 경우
