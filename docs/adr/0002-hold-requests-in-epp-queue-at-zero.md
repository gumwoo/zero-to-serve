# ADR-0002: 0개일 때 들어온 요청은 EPP 큐에 붙잡고, 큐 크기로 깨운다

- 상태: 제안
- 날짜: 2026-12-08
- 결정 근거의 성격: 재현 실험 (kind, llm-d-inference-sim, 조건마다 3회)
- 관련 실험: `results/2026-12-08-epp-scrape-30s/`, `results/2026-12-08-epp-scrape-5s/`, `results/2026-12-08-startupprobe-1s/`
- 관련: [ADR-0001](0001-kserve-llmisvc-with-llm-d.md), [TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md), llm-d/llm-d-router#4626

## 1. 문제와 제약

KServe v0.21.0의 `LLMInferenceService`는 `spec.scaling.keda`로 0개까지 줄일 수 있다. KServe가 이 경로를 검증하는 e2e 테스트(`test_llm_autoscaling_direct_keda_scale_to_zero`)는 EPP의 요청 비율로 깨우고, 0개일 때 들어온 요청은 실패한다고 전제한다. 테스트 주석에는 "KEDA has no request-buffering activator like Knative"라고 적혀 있다. 실제로 이 구성(아래 A)에서는 Pod가 Ready가 되기 전에 들어온 요청이 전부 503을 받았다.

테넌트가 엔드포인트를 쓰지 않을 때 0개로 내리는 것이 이 플랫폼의 전제이므로, 깨어나는 동안의 요청을 어떻게 다룰지 정해야 한다.

제약은 다음과 같다.

- KServe에는 Knative activator 같은 요청 보류 장치가 없다.
- llm-d EPP의 flow control은 기능 게이트(`flowControl`)가 기본 off이고, KServe v0.21.0 프리셋도 켜지 않는다.
- KServe v0.21.0에 묶인 EPP는 v0.10.0이다. 빈 풀에서 기다릴 시간을 따로 정하는 `NoEndpointRequestTTL`은 main에만 있고 v0.10.0에는 없다(소스에서 확인). v0.10.0에서는 `defaultRequestTTL`이 그 역할을 겸한다.

## 2. 검토한 대안

| 대안 | 장점 | 단점 | 운영 복잡도 |
|---|---|---|---|
| A. KServe e2e 방식: KEDA가 `rate(llm_d_epp_request_total + llm_d_epp_request_error_total [1m])`로 깨운다 | KServe가 검증하는 경로다. EPP 설정을 바꾸지 않는다 | Ready 전 요청은 모두 503이다. 클라이언트가 재시도해야 한다 | 낮음 |
| B. EPP flow control을 켜서 빈 풀에서 요청을 큐에 붙잡고, `llm_d_epp_flow_control_queue_size`를 트리거에 더한다 | 깨어나는 동안 요청이 실패하지 않는다. llm-d-router 문서도 빈 풀의 큐를 "scale-from-zero waiting room"으로 설명한다 | 첫 요청이 응답 없이 기다린다. 대기 요청 본문이 EPP 메모리에 쌓인다. 기본값이 아닌 기능 게이트에 기댄다 | 중간 |
| 0으로 줄이지 않는다(`minReplicas: 1`) | 콜드스타트가 없다 | GPU를 늘 차지해서, 쉬는 GPU를 다른 작업이 빌려 쓴다는 이 플랫폼의 전제가 사라진다 | 낮음 |

## 3. 결정과 trade-off

B를 쓰는 방향으로 제안한다. 아직 채택하지 않은 이유는 5절의 과잉 확장 문제가 남아 있어서다.

B의 설정은 `manifests/20-variant-b-flowcontrol-queue.yaml`에 있다. `featureGates: ["flowControl"]`, `defaultRequestTTL: 120s`, `maxBytes: 64Mi`를 인라인 EndpointPickerConfig로 넣고, KEDA 트리거는 큐 크기와 요청 비율을 더한 값으로 했다.

포기하는 것은 다음과 같다.

- 첫 요청의 응답 시간. 실패하지 않는 대신 깨어날 때까지 기다린다. 클라이언트나 중간 프록시의 timeout이 깨우는 시간보다 짧으면 결국 실패로 바뀐다.
- EPP 메모리. 대기 요청 본문을 EPP가 들고 있다. 상한은 `maxBytes`로 정했지만, 대기 요청이 늘 때 실제 메모리는 재지 않았다.
- 큐가 다 빠지기 전까지 큐 크기가 확장 신호로도 쓰인다. 이것이 5절의 과잉 확장으로 이어졌다.

되돌리는 방법: 인라인 EndpointPickerConfig에서 `flowControl` 게이트를 빼고 트리거를 A로 바꾸면 KServe 기본 동작으로 돌아간다.

알아채는 방법: `llm_d_epp_flow_control_queue_size`가 0으로 돌아오지 않거나, 큐에서 TTL로 버려진 요청이 생기면 깨우기가 실패한 것이다.

## 4. 본인 구현 범위

- upstream에 맡긴 것: EPP flow control 구현, KEDA prometheus 스케일러, KServe의 ScaledObject 생성
- 직접 만든 것: 두 구성의 매니페스트(`manifests/10-*`, `manifests/20-*`), EPP 수집 간격 설정(`manifests/prometheus/`), 깨우기 측정(`scripts/wake_test.py`, `scripts/compare.sh`)

## 5. 검증 결과

조건: kind 단일 노드(Kubernetes v1.37.0), KServe v0.21.0, EPP v0.10.0, KEDA 2.20.2(pollingInterval 5s, threshold 2, maxReplicas 3, cooldownPeriod 15s). 클라이언트는 1초마다 요청을 하나씩 병렬로 보내고 첫 200이 오면 멈춘다. 회차마다 0개로 내려간 것을 확인하고 40초 뒤에 시작했다. 아래 실패는 503 응답 수다.

| 조건 | A 첫 200까지 (3회) | A 실패 | B 첫 200까지 (3회) | B 실패 |
|---|---|---|---|---|
| 수집 30s | 36.4s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run1.json :: summary.first200_done --> / 27.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run2.json :: summary.first200_done --> / 28.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run3.json :: summary.first200_done --> | 36 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run1.json :: summary.codes["503"] --> / 27 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run2.json :: summary.codes["503"] --> / 28 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run3.json :: summary.codes["503"] --> | 39.7s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run1.json :: summary.first200_done --> / 37.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run2.json :: summary.first200_done --> / 36.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run3.json :: summary.first200_done --> | 0 / 0 / 0 |
| 수집 5s | 16.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run1.json :: summary.first200_done --> / 18.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run2.json :: summary.first200_done --> / 18.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run3.json :: summary.first200_done --> | 16 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run1.json :: summary.codes["503"] --> / 18 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run2.json :: summary.codes["503"] --> / 18 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run3.json :: summary.codes["503"] --> | 17.8s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run1.json :: summary.first200_done --> / 22.0s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run2.json :: summary.first200_done --> / 16.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run3.json :: summary.first200_done --> | 0 / 0 / 0 |
| 수집 5s, startupProbe 1s | 21.3s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run1.json :: summary.first200_done --> / 9.1s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run2.json :: summary.first200_done --> / 7.2s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run3.json :: summary.first200_done --> | 21 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run1.json :: summary.codes["503"] --> / 9 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run2.json :: summary.codes["503"] --> / 7 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run3.json :: summary.codes["503"] --> | 14.4s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run1.json :: summary.first200_done --> / 9.1s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run2.json :: summary.first200_done --> / 6.8s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run3.json :: summary.first200_done --> | 0 / 0 / 0 |

- B는 세 조건 모두 실패가 0건이었다. 붙잡힌 요청은 Pod가 Ready가 된 뒤 처리됐다.
- 첫 200까지의 시간은 트리거 종류보다 신호 경로가 정했다. 수집 간격 30s에서는 두 구성 모두 다음 Prometheus 수집 뒤 3~5초 안에 Pod가 생겼다. 수집 간격을 5s로 줄이고, startupProbe 주기를 1s로 줄이자([TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md)) 두 구성 모두 짧아졌다.
- 마지막 조건의 run1은 두 구성 모두 Pod sandbox 생성이 늦어서(containerd `RunPodSandbox` 11.5초, kubelet의 sandbox 요청 5초 지연) 길게 나왔다. 원인은 찾지 못했다.
- B는 수집 5s 조건과 마지막 조건의 여섯 번 모두 Pod를 3개(maxReplicas)까지 늘렸다. A는 1개에서 멈췄다. 초당 1건이라 1개면 충분했다. 깨어나는 동안 쌓인 대기 요청이 큐 크기에 그대로 잡혀 HPA의 AverageValue 목표 2를 넘었기 때문으로 추정한다. 3개로 늘어난 것은 두 가지로 확인했다. 수집 5s의 run1·2와 마지막 조건의 run1은 측정 로그(`compare5s.log`, `compare.log`)의 Pod 목록에 남아 있다. 나머지는 tenant-b의 `SuccessfulCreate` 이벤트로 확인했는데, 이벤트는 파일로 남기지 못했다.

검증하지 못한 것:

- 대기 요청이 많을 때의 EPP 메모리
- 실제 GPU의 콜드스타트(가중치 로드와 CUDA graph 캡처) 동안 `defaultRequestTTL` 120s와 클라이언트 timeout이 버티는지
- Envoy가 40초를 넘는 대기 요청을 끊지 않는지

## 6. 재검토 조건

이 ADR을 채택으로 올리려면 다음을 확인해야 한다.

- 깨우는 신호(큐가 비어 있지 않음)와 늘리는 신호(처리 중인 요청 수)를 나눴을 때, 같은 부하에서 1개에서 멈추는지 3회 확인한다.
- 대기 요청 수에 따른 EPP 메모리를 잰다.

반대로 다음 경우에는 A로 돌아가거나 다른 방식을 찾는다.

- KServe가 flow control이나 요청 보류를 기본 경로로 넣는 경우(이 ADR을 대체한다)
- 실제 GPU의 콜드스타트가 클라이언트 timeout보다 길어서, 붙잡아도 결국 실패하는 경우
