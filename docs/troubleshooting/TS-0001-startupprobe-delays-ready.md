# TS-0001: 서버가 이미 응답하는데 Pod Ready가 10초 늦다

- 상태: 해결 (이 저장소의 매니페스트에서 우회. upstream 템플릿은 그대로)
- 날짜: 발생 2026-12-07 / 해결 2026-12-08
- 대상: KServe
- 환경: kind (GPU 없음)
- 관련: [ADR-0002](../adr/0002-hold-requests-in-epp-queue-at-zero.md), kserve/kserve#5062, `results/2026-12-08-startupprobe-controlled/`, `results/2026-12-08-startupprobe-1s/`

## 1. 증상

0개에서 깨우는 시간을 재는데, Prometheus 수집 간격을 5s로 줄여 감지 구간을 줄이고 나니 Pod 생성에서 Ready까지가 가장 긴 구간으로 남았다. 회차마다 11~14초였다(아래 로그의 두 시각 차이). 시뮬레이터(llm-d-inference-sim)는 컨테이너가 시작되고 10ms 안에 포트를 열기 때문에(2026-12-07 컨테이너 로그로 확인, 원자료 파일은 남기지 못함), 이 시간의 대부분은 서버가 이미 응답할 수 있는 상태에서 흘렀다.

`results/2026-12-08-epp-scrape-5s/compare5s.log`에서 각 회차 첫 Pod의 생성 시각과 Ready 시각:

```
== run1 A 00:37:55
pod_created=2026-12-08T00:37:59Z ready=2026-12-08T00:38:11Z
== run1 B 00:38:52
pod_created=2026-12-08T00:38:59Z ready=2026-12-08T00:39:10Z
== run2 A 00:40:08
pod_created=2026-12-08T00:40:14Z ready=2026-12-08T00:40:25Z
== run2 B 00:41:13
pod_created=2026-12-08T00:41:22Z ready=2026-12-08T00:41:36Z
== run3 A 00:42:22
pod_created=2026-12-08T00:42:29Z ready=2026-12-08T00:42:40Z
== run3 B 00:43:38
pod_created=2026-12-08T00:43:44Z ready=2026-12-08T00:43:55Z
```

`Unhealthy` 이벤트는 없었다. 이 시간 동안 A 구성으로 들어온 요청은 전부 503이었고, B 구성에서는 요청이 EPP 큐에서 기다렸다.

재현 방법:

1. `manifests/10-*` 또는 `manifests/20-*`에서 startupProbe 덮어쓰기를 지운 버전을 적용한다(KServe 프리셋 그대로).
2. 0개로 내려간 뒤 `scripts/compare.sh`로 깨우고, 출력의 `pod_created`와 `ready`를 비교한다.

## 2. 환경

| 항목 | 값 |
|---|---|
| 버전 | kind v0.33.0, Kubernetes v1.37.0, KServe v0.21.0, llm-d-inference-sim `1d5ad96` |
| 관련 설정 | KServe 프리셋이 만드는 메인 컨테이너 probe: startupProbe `/health` 주기 10s·실패 허용 60회, readinessProbe 주기 1s, livenessProbe 주기 10s |
| 실행 위치 | Windows 11 PC의 Docker Desktop(WSL2) 위 kind 단일 노드 |

## 3. 가설

| # | 가설 | 그렇게 생각한 근거 | 확인 방법 | 결과 |
|---|---|---|---|---|
| 1 | 시뮬레이터가 늦게 뜬다 | Ready가 늦다 | 컨테이너 로그의 포트 오픈 시각, `/health` 핸들러 소스 | 배제. 시작 후 10ms 안에 포트를 열고, `/health`는 조건 없이 바로 200을 돌려준다 |
| 2 | readinessProbe가 몇 번 실패한 뒤 성공한다 | readinessProbe 주기가 1s인데 10초가 걸린다 | Pod 이벤트 | 배제. `Unhealthy` 이벤트가 없었다 |
| 3 | startupProbe가 끝나기 전에는 readinessProbe가 돌지 않고, startupProbe 주기 10s 때문에 첫 성공이 늦다 | 프리셋에 startupProbe 주기 10s가 있고, 지연이 10초 근처에 몰려 있다 | startupProbe만 바꾼 통제 실험, kubelet 소스 | 확인 |

## 4. 원인

KServe v0.21.0의 `config/llmisvcconfig/config-llm-template.yaml`은 메인 컨테이너에 다음 startupProbe를 넣는다. kserve/kserve#5062에서 들어왔고, main도 같다.

```yaml
startupProbe:
  httpGet:
    path: /health
    port: 8000
    scheme: '{{ if .GlobalConfig.EnableTLS }}HTTPS{{else}}HTTP{{- end }}'
  failureThreshold: 60
  periodSeconds: 10
```

kubelet v1.37.0의 probe 동작과 이 설정이 만나서 Ready가 늦어진다.

- probe worker는 생성되자마자 한 번 돌고(`pkg/kubelet/prober/worker.go:187`), 그 뒤로는 `periodSeconds` 간격의 ticker로 돈다(`worker.go:169`). Pod가 막 추가된 시점에는 컨테이너 ID가 아직 없어서 첫 실행은 결과 없이 끝난다(`worker.go:236-242`, "Either the container has not been created yet"). 그래서 startup probe의 첫 실제 시도는 한 주기 뒤인 약 10초 시점이다.
- 컨테이너가 시작됐을 때 probe를 바로 다시 돌려 주는 수동 트리거는 readiness worker에만 걸린다(`prober_manager.go:361-366`). startup worker에는 없다.
- startup probe가 성공하기 전에는 readiness probe도 돌지 않는다(`worker.go:341-345`, "Disable other probes until container has started").

kserve/kserve#5062 본문은 빨리 뜨는 모델이면 `/health`가 성공하는 즉시 넘어간다고 설명하지만, 위 동작 때문에 실제로는 최대 한 주기를 더 기다린다. 같은 내용의 KServe 이슈는 찾지 못했다(2026-12-08, `startupProbe`로 검색). probe 병합 관련 이슈로 kserve/kserve#6379가 열려 있지만, 핸들러 종류가 바뀔 때 두 핸들러가 함께 남는 문제라 이것과는 다르다.

## 5. 해결

`LLMInferenceService` spec에서 메인 컨테이너의 startupProbe를 덮어썼다. 기다려 주는 시간(10분)은 그대로 두고 주기만 줄였다.

```yaml
startupProbe:
  httpGet: {path: /health, port: 8000, scheme: HTTP}
  periodSeconds: 1
  failureThreshold: 600
```

| 대안 | 장점 | 단점 | 선택 |
|---|---|---|---|
| spec에서 startupProbe 주기를 1s로 덮어쓴다 | 허용 시간은 프리셋과 같다. 프리셋 병합 뒤에도 Deployment까지 반영되는 것을 확인했다 | 로딩 중 `/health` 호출이 최대 10배 많아진다. 테넌트마다 같은 덮어쓰기를 넣어야 한다 | 선택 |
| startupProbe를 없앤다 | 가장 빠르다 | 로딩이 긴 실제 모델에서 livenessProbe가 로딩 중인 컨테이너를 재시작할 수 있다. #5062가 startupProbe를 넣은 이유가 이것이다 | |
| 프리셋 템플릿의 주기를 upstream에서 줄인다 | 모든 사용자에게 적용된다 | 이 저장소에서 정할 수 없다 | upstream 보고 후보 |

덮어쓴 값은 처음에 바로 반영되지 않았다. `LLMInferenceService`의 generation이 3인데 observedGeneration이 2에 머물렀다. 확인해 보니 llmisvc 컨트롤러가 01:14:39에 리더 lease 갱신에 실패해(`context deadline exceeded`) 재시작했고, 재시작 뒤 reconcile하면서 반영됐다. 병합 문제가 아니었다.

## 6. 검증

검증한 것:

KServe가 만든 Deployment를 복사해 startupProbe만 바꾼 세 가지 버전을 차례로 띄웠다(`results/2026-12-08-startupprobe-controlled/`, `scripts/probe_bench.sh`). 컨테이너 시작에서 Ready까지 걸린 초:

| 회차 | 주기 10s (KServe 기본) | 주기 1s | startupProbe 없음 |
|---|---|---|---|
| run1 | 10 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s10 run1 create->start \d+ start->ready (\d+)/ --> | 0 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s1 run1 create->start \d+ start->ready (\d+)/ --> | 1 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-nostartup run1 create->start \d+ start->ready (\d+)/ --> |
| run2 | 10 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s10 run2 create->start \d+ start->ready (\d+)/ --> | 1 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s1 run2 create->start \d+ start->ready (\d+)/ --> | 0 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-nostartup run2 create->start \d+ start->ready (\d+)/ --> |
| run3 | 10 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s10 run3 create->start \d+ start->ready (\d+)/ --> | 1 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-s1 run3 create->start \d+ start->ready (\d+)/ --> | 0 <!-- src: ../../results/2026-12-08-startupprobe-controlled/probe_bench.log :: /pt-nostartup run3 create->start \d+ start->ready (\d+)/ --> |

같은 실험을 그 전에 한 번 더 돌렸을 때도 주기 10s는 9/10/11초, 주기 1s는 1/1/1초, startupProbe 없음은 1/0/0초였다. 그때 출력은 파일로 남기지 못했다.

덮어쓰기를 넣고 A/B 깨우기를 3회씩 다시 쟀다(`results/2026-12-08-startupprobe-1s/compare.log`). run2·3에서 Pod 생성부터 Ready까지가 A 1·2초, B 3·2초로 줄었다. run1은 A 16초, B 8초였는데, 이번에는 probe가 아니라 Pod sandbox 생성이 늦었다. 컨테이너 시작에서 Ready까지만 보면 run1도 A 3초, B 0초였다.

검증하지 못한 것:

- run1에서만 sandbox 생성이 늦어진 원인(A는 containerd `RunPodSandbox` 11.5초, B는 Pod 생성 후 kubelet의 sandbox 요청까지 5초).
- 실제 vLLM에서의 효과. 가중치 로드가 끝난 뒤 0~10초가 더 붙을 것으로 예측하지만 GPU에서 재지 않았다.

## 7. 재발 방지

- `manifests/10-*`, `manifests/20-*`에 덮어쓰기와 그 이유를 주석으로 남겼다.
- KServe나 Kubernetes 버전을 올리면 `scripts/probe_bench.sh`로 같은 통제 실험을 다시 돌린다.
- upstream에 보고할 후보로 README의 "하다가 걸린 upstream 문제"에 올렸다. 아직 보고하지 않았다.

## 8. 참고 문서

| 문서 | 링크 | 무엇을 확인했는가 |
|---|---|---|
| KServe 프리셋 템플릿 | https://github.com/kserve/kserve/blob/v0.21.0/config/llmisvcconfig/config-llm-template.yaml | 메인 컨테이너 startupProbe 주기 10s, 실패 허용 60회 |
| kserve/kserve#5062 | https://github.com/kserve/kserve/issues/5062 | startupProbe를 넣은 이유와, 빠른 모델은 바로 넘어간다는 설명 |
| kubelet probe worker | https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/prober/worker.go | 첫 실행이 컨테이너 ID 없이 끝나는 동작, startup 전 readiness 비활성 |
| kubelet probe manager | https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/kubelet/prober/prober_manager.go | 수동 트리거가 readiness worker에만 걸림 |
| kserve/kserve#6379 | https://github.com/kserve/kserve/issues/6379 | probe 병합 이슈가 이번 문제와 다른지 |
