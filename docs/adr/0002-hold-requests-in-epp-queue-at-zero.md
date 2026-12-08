# ADR-0002: 0개일 때 들어온 요청은 EPP 큐에 붙잡고, 큐 크기로 깨운다

- 상태: 채택 (kind와 llm-d-inference-sim 기준. 실제 GPU 콜드스타트는 6절 재검토 조건)
- 날짜: 2026-12-08
- 결정 근거의 성격: 재현 실험 (kind, llm-d-inference-sim, 깨우기 비교는 조건마다 3~10회, HPA 안정화 재현과 EPP 메모리는 케이스마다 1회)
- 관련 실험: `results/2026-12-08-epp-scrape-30s/`, `results/2026-12-08-epp-scrape-5s/`, `results/2026-12-08-startupprobe-1s/`, `results/2026-12-08-aigw-v1.3.0/`, `results/2026-12-08-split-triggers/`, `results/2026-12-08-hpa-stabilization/`, `results/2026-12-08-epp-queue-memory/`, `results/2026-12-08-hpa-behavior-blocked/`
- 관련: [ADR-0001](0001-kserve-llmisvc-with-llm-d.md), [TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md), [TS-0002](../troubleshooting/TS-0002-epp-extproc-filter-duplicated.md), llm-d/llm-d-router#4626, kserve/kserve#6715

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
| B. EPP flow control을 켜서 빈 풀에서 요청을 큐에 붙잡고, `llm_d_epp_flow_control_queue_size`로 깨운다 | 깨어나는 동안 요청이 실패하지 않는다. llm-d-router 문서도 빈 풀의 큐를 "scale-from-zero waiting room"으로 설명한다 | 첫 요청이 응답 없이 기다린다. 대기 요청 본문이 EPP 메모리에 쌓인다. 기본값이 아닌 기능 게이트에 기댄다 | 중간 |
| 0으로 줄이지 않는다(`minReplicas: 1`) | 콜드스타트가 없다 | GPU를 늘 차지해서, 쉬는 GPU를 다른 작업이 빌려 쓴다는 이 플랫폼의 전제가 사라진다 | 낮음 |

## 3. 결정과 trade-off

B를 채택한다. 처음 제안할 때 채택 조건으로 둔 두 가지(EPP 메모리, HPA 안정화 창)를 확인했고, 둘 다 B를 버릴 이유는 아니었다. 대신 아래 trade-off에 그 결과를 넣었다.

B의 설정은 `manifests/20-variant-b-flowcontrol-queue.yaml`에 있다. `featureGates: ["flowControl"]`, `defaultRequestTTL: 120s`, `maxBytes: 64Mi`를 인라인 EndpointPickerConfig로 넣었다. KEDA 트리거는 둘로 나눴다.

- `epp-queue-wake`: 큐 크기. activation은 0보다 크면 켜지고, 목표값은 1,000,000이라 HPA의 Pod 수 계산에는 사실상 끼지 않는다. 깨우는 일만 한다.
- `epp-request-rate`: `rate(llm_d_epp_request_total[1m])`, Pod당 목표 2. A와 같은 신호로 Pod 수를 정한다.

처음에는 큐 크기와 요청 rate를 더한 값 하나로 깨우고 늘렸는데, 깨어나는 동안 쌓인 대기 요청(도착 속도 × 깨우는 시간)이 그대로 Pod 수 계산에 들어가 maxReplicas까지 늘었다(5절).

포기하는 것은 다음과 같다.

- 첫 요청의 응답 시간. 실패하지 않는 대신 깨어날 때까지 기다린다. 클라이언트나 중간 프록시의 timeout이 깨우는 시간보다 짧으면 결국 실패로 바뀐다.
- EPP 메모리. 대기 요청 본문을 EPP가 들고 있고, `maxBytes`는 이 메모리를 묶어 주지 않는다. 큐가 64Mi를 세는 동안 EPP RSS는 530MiB 안팎이었고, 깨워서 내보내는 동안 580MiB를 넘었다(5절). EPP 컨테이너의 메모리 request는 500Mi다. 붙잡힌 요청마다 고루틴도 2개쯤 는다.
- 깨우기가 Prometheus에 달려 있다. Prometheus가 응답하지 못하는 동안에는 붙잡힌 요청이 `defaultRequestTTL`(120s)을 다 기다린 뒤 503을 받는다. A도 Prometheus로 깨우지만 A의 클라이언트는 바로 503을 받는다는 점이 다르다.
- 0으로 내려간 뒤 5분 안에 다시 깨우면 예전 Pod 수로 뜰 수 있다(5절). 창을 줄일 HPA `behavior`를 KServe v0.21.0에서는 넣을 수 없어서(5절) 그대로 둔다. HPA 기본값에서 오는 동작이라 A에도 해당할 것으로 보지만 A로는 재현하지 않았다.
- 큐로 Pod 수를 늘리지 않는다. 떠 있는 Pod가 포화돼 큐가 쌓여도 그것만으로는 늘지 않고, 처리된 요청의 rate가 1분 창에 반영된 뒤에야 늘어난다. 깨어나는 순간 큰 요청 묶음이 몰려도 처음에는 1개로 받는다.

되돌리는 방법: 인라인 EndpointPickerConfig에서 `flowControl` 게이트를 빼고 트리거를 A로 바꾸면 KServe 기본 동작으로 돌아간다.

알아채는 방법: `llm_d_epp_flow_control_queue_size`가 0으로 돌아오지 않거나, 큐에서 TTL로 버려진 요청이 생기면 깨우기가 실패한 것이다. EPP 로그의 `Flow control request drop summary`에 버린 사유별 개수가 남는다. 메모리는 EPP의 `process_resident_memory_bytes`를 큐 크기와 함께 본다.

## 4. 본인 구현 범위

- upstream에 맡긴 것: EPP flow control 구현, KEDA prometheus 스케일러, KServe의 ScaledObject 생성
- 직접 만든 것: 두 구성의 매니페스트와 B의 트리거 분리(`manifests/10-*`, `manifests/20-*`), EPP 수집 간격 설정(`manifests/prometheus/`), 깨우기 측정(`scripts/wake_test.py`, `scripts/compare.sh`), EPP 카운트 점검(`scripts/epp_count_probe.sh`), HPA 안정화 재현(`scripts/hpa_stabilization_repro.sh`, `scripts/load.py`), 큐 메모리 측정(`scripts/epp_queue_memory.sh`, `scripts/hold_burst.py`)

## 5. 검증 결과

조건: kind 단일 노드(Kubernetes v1.37.0), KServe v0.21.0, EPP v0.10.0, KEDA 2.20.2(pollingInterval 5s, threshold 2, maxReplicas 3, cooldownPeriod 15s). 아래 표의 세 조건은 KServe v0.21.0 설치 스크립트가 넣은 Envoy AI Gateway v1.1.0에서 쟀다. 이 버전에서는 요청 하나가 EPP를 16번 거쳤다([TS-0002](../troubleshooting/TS-0002-epp-extproc-filter-duplicated.md)). 클라이언트는 1초마다 요청을 하나씩 병렬로 보내고 첫 200이 오면 멈춘다. 회차마다 0개로 내려간 것을 확인하고 40초 뒤에 시작했다. 아래 실패는 503 응답 수다.

| 조건 | A 첫 200까지 (3회) | A 실패 | B 첫 200까지 (3회) | B 실패 |
|---|---|---|---|---|
| 수집 30s | 36.4s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run1.json :: summary.first200_done --> / 27.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run2.json :: summary.first200_done --> / 28.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run3.json :: summary.first200_done --> | 36 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run1.json :: summary.codes["503"] --> / 27 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run2.json :: summary.codes["503"] --> / 28 <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_A_run3.json :: summary.codes["503"] --> | 39.7s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run1.json :: summary.first200_done --> / 37.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run2.json :: summary.first200_done --> / 36.3s <!-- src: ../../results/2026-12-08-epp-scrape-30s/wake_B_run3.json :: summary.first200_done --> | 0 / 0 / 0 |
| 수집 5s | 16.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run1.json :: summary.first200_done --> / 18.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run2.json :: summary.first200_done --> / 18.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run3.json :: summary.first200_done --> | 16 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run1.json :: summary.codes["503"] --> / 18 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run2.json :: summary.codes["503"] --> / 18 <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_A_5s_run3.json :: summary.codes["503"] --> | 17.8s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run1.json :: summary.first200_done --> / 22.0s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run2.json :: summary.first200_done --> / 16.2s <!-- src: ../../results/2026-12-08-epp-scrape-5s/wake_B_5s_run3.json :: summary.first200_done --> | 0 / 0 / 0 |
| 수집 5s, startupProbe 1s | 21.3s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run1.json :: summary.first200_done --> / 9.1s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run2.json :: summary.first200_done --> / 7.2s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run3.json :: summary.first200_done --> | 21 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run1.json :: summary.codes["503"] --> / 9 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run2.json :: summary.codes["503"] --> / 7 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_A_sp1_run3.json :: summary.codes["503"] --> | 14.4s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run1.json :: summary.first200_done --> / 9.1s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run2.json :: summary.first200_done --> / 6.8s <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run3.json :: summary.first200_done --> | 0 / 0 / 0 |

- B는 세 조건 모두 실패가 0건이었다. 붙잡힌 요청은 Pod가 Ready가 된 뒤 처리됐다.
- 첫 200까지의 시간은 트리거 종류보다 신호 경로가 정했다. 수집 간격 30s에서는 두 구성 모두 다음 Prometheus 수집 뒤 3~5초 안에 Pod가 생겼다. 수집 간격을 5s로 줄이고, startupProbe 주기를 1s로 줄이자([TS-0001](../troubleshooting/TS-0001-startupprobe-delays-ready.md)) 두 구성 모두 짧아졌다.
- 마지막 조건의 run1은 두 구성 모두 Pod sandbox 생성이 늦어서(containerd `RunPodSandbox` 11.5초, kubelet의 sandbox 요청 5초 지연) 길게 나왔다. 원인은 찾지 못했다.
- B는 수집 5s 조건과 마지막 조건에서 Pod를 3개(maxReplicas)까지 늘렸다. A는 1개에서 멈췄다. 초당 1건이라 1개면 충분했다. 3개로 늘어난 것은 수집 5s의 run1·2와 마지막 조건의 run1은 측정 로그(`compare5s.log`, `compare.log`)의 Pod 목록으로, 나머지는 tenant-b의 이벤트로 확인했는데 이벤트는 파일로 남기지 못했다.

과잉 확장의 원인은 두 가지가 겹친 것이었다. Prometheus에 남은 기록을 1초 단위로 다시 보니, 수집 5s 세 회차와 마지막 조건의 run1·2에서는 큐 크기 최대값이 5 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-B-before-upgrade.txt :: /startupprobe1s-run2 \S+ queue_max=(\d+)/ -->~22 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-B-before-upgrade.txt :: /scrape5s-run2 \S+ queue_max=(\d+)/ -->, 요청 rate 최대값이 2.91 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-B-before-upgrade.txt :: /startupprobe1s-run2 \S+ queue_max=\d+ rate_max=(\S+)/ -->~6.41 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-B-before-upgrade.txt :: /scrape5s-run2 \S+ queue_max=\d+ rate_max=(\S+)/ -->로 둘 다 목표 2를 넘었다(`results/2026-12-08-epp-duplicate-extproc/prometheus-B-before-upgrade.txt`). 큐는 깨어나는 동안 쌓인 대기 요청이고, rate는 TS-0002의 16배 중복 때문에 부풀어 큐가 빈 뒤에도 1분 가까이 2를 넘었다. 마지막 조건의 run3은 큐 최대 3, rate 최대 2.13 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-run3B-startupprobe-1s.txt :: /01:24:10 (\d+\.\d\d)/ -->이라 계산상 2개가 최대인데도 3개가 기록됐다. 아래 HPA 안정화 창 때문이었다. 뒤의 재현 실험에서 사유가 빈 "New size: 3; reason: " 이벤트의 첫 발생 시각이 01:24:16으로 남아 있었고, 이는 run3이 깨어난 직후다(run2에서 3개가 된 지 5분이 지나지 않았다).

AI Gateway를 v1.3.0으로 올리고 트리거를 나누며 다시 쟀다. 조건은 수집 5s, startupProbe 1s로 같고, 회차마다 첫 200 뒤 60초 동안의 최대 replica 수를 함께 남겼다.

| 조건 | 구성 | 회차 | 첫 200까지 | 실패 | 60초 안 최대 Pod 수 |
|---|---|---|---|---|---|
| AI Gateway v1.3.0 | A | 5 | 4.0~10.1s | 503 4~10건 | 5회 모두 1 |
| AI Gateway v1.3.0 | B (합친 트리거) | 5 | 10.6~14.1s | 0건 | 1 / 1 / 1 / 1 / 3 |
| AI Gateway v1.3.0, 트리거 분리 | B | 10 | 3.2~15.9s | 0건 | 3 / 1 / 1 / 1 / 1 / 1 / 1 / 1 / 1 / 1 |

회차별 값은 `results/2026-12-08-aigw-v1.3.0/compare.log`, `results/2026-12-08-split-triggers/compare.log`에 있고, 큐와 rate의 회차별 최대값은 각 폴더의 `prometheus-B-per-run.txt`에 있다.

- AI Gateway만 올렸을 때 B의 rate 최대값은 0.200~0.264로 내려갔고, 3개로 늘어난 것은 5회 중 1회였다. 그 run5에서는 KEDA가 0에서 1로 올린 02:40:00 직후 큐 샘플이 9였고, HPA가 02:40:05에 3개로 올렸다(사유 `external metric s0-prometheus ... above target`). 나머지 회차는 HPA가 큐가 빠진 뒤에 계산한 것으로 보인다. 결국 HPA가 도는 시점에 따라 갈렸다.
- 트리거를 나눈 뒤에는 회차마다 큐가 최대 1~14까지 찼지만, run2~10의 아홉 번 모두 1개에서 멈췄다.
- 분리 후 run1의 3개는 큐 때문이 아니다. 이벤트 사유가 빈 문자열("New size: 3; reason: ")이었고, 직전 과잉 확장(02:40:05)에서 4분 47초 뒤였다. 이 HPA에는 `behavior`가 없어서 kube-controller-manager 기본값인 5분 동안의 최대 권고값을 쓴다(Kubernetes v1.37.0 `pkg/controller/podautoscaler/horizontal.go`의 `stabilizeRecommendation`). KEDA가 0으로 내린 동안에는 HPA가 계산을 건너뛰어 예전 권고값 3이 남아 있고, 다시 1로 깨어났을 때 메트릭은 1을 원해도 안정화된 값 3으로 올린다. 메트릭으로 정한 사유가 없어 사유가 비어 남는다.
- 이 경로를 일부러 재현했다(`scripts/hpa_stabilization_repro.sh`, `results/2026-12-08-hpa-stabilization/`). 8 rps로 60초 부하를 줘 요청 rate 트리거로 3개까지 늘리고(04:13:15, 사유 `external metric s1-prometheus ... above target`), KEDA가 0으로 내린 뒤(04:14:38) 30초 지나 요청 4개로 깨웠다. KEDA가 1로 올리고 9초 뒤 HPA가 3으로 올렸고(04:15:20, 사유 없음), HPA의 `AbleToScale` 조건은 `ScaleDownStabilized`였다. 3개는 KEDA가 다시 0으로 내릴 때까지 1분 넘게 떠 있었다. 대조로 부하가 끝나고 512초 뒤(창 밖) 깨웠을 때는 1개에서 멈췄고 조건은 `ReadyForNewScale`이었다. 한 번씩만 돌렸다.
- AI Gateway를 올린 뒤의 A/B 비교에서 요청 시작부터 Pod 생성까지가 A는 2~6초, B는 8~12초로 벌어졌다. 그 전 조건에서는 비슷했다. KEDA의 ScaledObject별 폴링 시점과 Prometheus 수집 시점이 어긋난 결과로 추정하지만 확인하지 못했다. 같은 시간대에 KEDA의 Prometheus 쿼리가 여러 번 timeout으로 실패했다(`results/2026-12-08-aigw-v1.3.0/prometheus-B-per-run.txt`).

대기 요청을 붙잡는 동안의 EPP 메모리를 쟀다(`scripts/epp_queue_memory.sh`, `results/2026-12-08-epp-queue-memory/`). keda-operator를 0으로 내려 깨우지 못하게 한 뒤 요청을 한꺼번에 보내 20초 붙잡은 다음 keda-operator를 되돌렸고, 요청이 모두 끝날 때까지 EPP의 `/metrics`를 1초 간격으로 읽었다. CPU가 포화된 동안에는 읽기 자체가 늦어 간격이 최대 30초 넘게 벌어졌다. 케이스마다 한 번씩 돌렸다. 아래 "큐가 가득 찬 동안" 값은 받아들인 요청이 모두 큐에 있던 샘플만 모은 것이다(`full-queue-summary.txt`). `run.log`의 `_held` 값은 큐가 빠지는 동안도 포함한다. 케이스별 유효성은 그 폴더의 `notes.txt`에 적었다.

- 본문이 77바이트인 요청 1000개: 고루틴이 163에서 2164 <!-- src: ../../results/2026-12-08-epp-queue-memory/run.log :: /queue_max=1000 .*goroutines_max_held=(\d+)/ -->로 늘었다. 요청당 2개쯤이다. RSS는 75.4 <!-- src: ../../results/2026-12-08-epp-queue-memory/run.log :: /queue_max=1000 .*rss_before_mib=(\S+)/ -->에서 126.0MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/run.log :: /queue_max=1000 .*rss_max_held_mib=(\S+)/ -->였고, 1000개 모두 깨운 뒤 200을 받았다. 새 요청이 없는데도 큐가 가득 찬 74초 동안 RSS가 101.3MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/full-queue-summary.txt :: /n1000_b16 .*rss_first_full_mib=(\S+)/ -->에서 계속 올랐고(64KB 케이스도 같았다), 이유는 찾지 못했다.
- 본문이 256KB인 요청 300개: 255개가 큐에 들어가 큐가 센 바이트가 66,862,275 <!-- src: ../../results/2026-12-08-epp-queue-memory/run-overflow.log :: /queue_bytes_max=(\d+)/ -->로 `maxBytes` 64Mi에 닿았고, 나머지 45개는 바로 503을 받았다. EPP 로그의 사유는 `RejectedNoEndpoints`였다. 엔드포인트가 0개일 때 큐가 차면 이 사유로 거절하는 것이 EPP v0.10.0의 의도된 동작이다(`processor.go` 311~321행). 큐가 가득 찬 동안 RSS는 72.0 <!-- src: ../../results/2026-12-08-epp-queue-memory/run-overflow.log :: /rss_before_mib=(\S+)/ -->에서 522.6 <!-- src: ../../results/2026-12-08-epp-queue-memory/full-queue-summary.txt :: /n300_b262144 .*rss_first_full_mib=(\S+)/ -->~532.6MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/full-queue-summary.txt :: /n300_b262144 .*rss_max_full_mib=(\S+)/ -->, heap_inuse는 최대 485.7MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/full-queue-summary.txt :: /n300_b262144 .*heap_max_full_mib=(\S+)/ -->였다. 큐가 센 63.8MiB의 7배 남짓이다. 깨운 뒤 요청을 내보내는 동안에는 RSS가 580.9MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/run-overflow.log :: /rss_max_held_mib=(\S+)/ -->까지 더 올랐다. `maxBytes`는 큐가 세는 양만 묶고 EPP 메모리 전체는 묶지 않는다. 늘어난 사본이 어디서 생기는지(ext_proc 본문 조각, 요청 파싱)는 추적하지 않았다. 255개는 깨운 뒤 200을 받았다.
- 본문이 64KB인 요청 200개는 큐가 가득 찬 동안 RSS가 77.5 <!-- src: ../../results/2026-12-08-epp-queue-memory/run.log :: /queue_bytes_max=13119400 .*rss_before_mib=(\S+)/ -->에서 180.4MiB <!-- src: ../../results/2026-12-08-epp-queue-memory/full-queue-summary.txt :: /n200_b65536 .*rss_max_full_mib=(\S+)/ -->로 올라 같은 경향이었다. 다만 이 케이스는 깨우지 못했다. 그 사이 노드 CPU가 포화돼 Prometheus가 liveness 실패로 재시작됐고, HPA는 외부 메트릭을 읽지 못했다는 이벤트를 남겼다. 200개 모두 TTL 120s 뒤 503을 받았다. Prometheus 중단이 원인이라는 것은 시각으로만 추정했다. 0에서 1로 깨우는 것은 HPA가 아니라 keda-operator가 직접 Prometheus를 읽어 하는 일인데, 케이스마다 keda-operator Pod를 새로 띄워 그때의 로그가 남지 않았다. Prometheus가 probe에 실패하던 04:46~04:49의 1000개 케이스는 늦게나마 깨어났다. 같은 시간대의 64KB 1100개 케이스는 클라이언트 연결이 끊겨 무효로 뒀다.

재기동 문제를 막으려고 `spec.scaling.keda.advanced.horizontalPodAutoscalerConfig.behavior`로 scaleDown 안정화 창을 60s로 줄여 보려 했지만, KServe v0.21.0에서는 설정할 수 없었다(`results/2026-12-08-hpa-behavior-blocked/notes.txt`). CRD의 CEL 규칙이 `has()` 없이 `horizontalPodAutoscalerConfig.name`을 읽는다. name을 빼면 "no such key"로 거부된다. `name: ""`을 넣으면 admission은 통과하지만, 컨트롤러가 프리셋을 합친 뒤 같은 규칙으로 다시 검증하다 실패해 Ready=False(`InvalidRenderedConfig`)가 되고 HPA의 `behavior`는 비어 있었다. upstream에 kserve/kserve#6715 이슈와 #6716 PR이 열려 있고, master도 아직 같은 규칙이다. 그래서 창을 줄였을 때 축소가 출렁이는지는 재지 못했다.

검증하지 못한 것:

- HPA scaleDown 창을 줄였을 때의 재기동과 축소 출렁임(KServe v0.21.0에서 설정 불가)
- `maxBytes`를 넘는 EPP 메모리가 어디서 생기는지, 새 요청 없이 붙잡고만 있는 동안에도 메모리가 계속 오르는 이유
- 64KB 200개 케이스에서 깨우지 못한 원인(keda-operator 로그 없음)
- 실제 GPU의 콜드스타트(가중치 로드와 CUDA graph 캡처) 동안 `defaultRequestTTL` 120s와 클라이언트 timeout이 버티는지
- Envoy가 40초를 넘는 대기 요청을 끊지 않는지

## 6. 재검토 조건

제안 단계에서 채택 조건으로 둔 두 가지의 결과는 다음과 같다.

- 대기 요청 수에 따른 EPP 메모리: 쟀다(5절). 본문이 큰 요청이 몰리면 EPP 메모리가 `maxBytes`의 7배 남짓까지 올라가고, 깨워서 내보내는 동안 더 오른다. B를 버릴 정도는 아니지만, 테넌트의 요청 본문 크기에 맞춰 `maxBytes`와 EPP 메모리 request를 함께 정해야 한다.
- HPA 안정화 창: KServe v0.21.0에서 바꿀 수 없어서 기본 5분을 받아들였다(3절).

다음 경우에는 다시 본다.

- kserve/kserve#6716이 들어간 KServe로 올리면 scaleDown 창을 60s로 줄여, 5분 안 재기동이 1개로 뜨는지와 떠 있는 동안의 축소가 출렁이는지 잰다.
- 큰 본문을 받는 테넌트에서 EPP가 메모리 때문에 OOM으로 죽거나 노드 메모리 압박을 일으키면 `maxBytes`를 낮추거나 EPP 메모리 request를 올린다.

반대로 다음 경우에는 A로 돌아가거나 다른 방식을 찾는다.

- KServe가 flow control이나 요청 보류를 기본 경로로 넣는 경우(이 ADR을 대체한다)
- 실제 GPU의 콜드스타트가 클라이언트 timeout이나 `defaultRequestTTL`보다 길어서, 붙잡아도 결국 실패하는 경우
