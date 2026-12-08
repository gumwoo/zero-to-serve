# TS-0002: 요청 하나에 EPP 요청 카운터가 16씩 오른다

- 상태: 해결 (클러스터의 Envoy AI Gateway를 v1.3.0으로 올림. KServe v0.21.0 설치 스크립트의 고정값은 v1.1.0 그대로)
- 날짜: 발생 2026-12-07(설치 때부터) / 발견·해결 2026-12-08
- 대상: Envoy AI Gateway (KServe 설치 스크립트가 고정한 버전)
- 환경: kind (GPU 없음)
- 관련: [ADR-0002](../adr/0002-hold-requests-in-epp-queue-at-zero.md), theagentrouter/agent-router#2887, `results/2026-12-08-epp-duplicate-extproc/`, `results/2026-12-08-aigw-v1.3.0/`

## 1. 증상

B 구성(EPP flow control로 요청을 붙잡고 큐 크기와 요청 rate의 합으로 깨움)이 초당 1건 부하에서 Pod를 maxReplicas까지 늘리는 원인을 찾다가 발견했다.

startupProbe 1s 조건의 run3 B에서 클라이언트는 요청을 7개 보냈고 모두 200을 받았다(`results/2026-12-08-startupprobe-1s/wake_B_sp1_run3.json`의 `sent` 7 <!-- src: ../../results/2026-12-08-startupprobe-1s/wake_B_sp1_run3.json :: summary.sent -->). 그런데 같은 시간 Prometheus에 남은 tenant-b의 `llm_d_epp_request_total` 합계는 5초 사이에 3120 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-run3B-startupprobe-1s.txt :: /01:24:05 (\d{4})/ -->에서 3232 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/prometheus-run3B-startupprobe-1s.txt :: /01:24:10 (\d{4})/ -->로, 112 올랐고, 클라이언트가 멈춘 뒤에도 `rate(...[1m])`가 2를 넘은 채로 1분 가까이 남았다(`results/2026-12-08-epp-duplicate-extproc/prometheus-run3B-startupprobe-1s.txt`에서 발췌).

```
## sum(llm_d_epp_request_total{namespace="tenant-b"})
01:24:05 3120
01:24:10 3232
## sum(rate(llm_d_epp_request_total{namespace="tenant-b"}[1m]))
01:24:10 2.1334146062707147
01:24:15 2.03384905934481
...
01:25:00 2.03654877716156
01:25:05 0
```

112는 7의 16배다. 요청을 하나씩 보내며 EPP Pod의 `/metrics`를 직접 읽어 보니 요청 하나마다 16씩 올랐다(`probe-tenant-b-aigw-v1.1.0.txt`).

```
req=1 code=200 epp_request_total_delta=16 model_server_success_delta=1 epp_received_log_lines=16
req=2 code=200 epp_request_total_delta=16 model_server_success_delta=1 epp_received_log_lines=16
req=3 code=200 epp_request_total_delta=16 model_server_success_delta=1 epp_received_log_lines=16
```

재현 방법:

1. KServe v0.21.0 설치 스크립트로 의존성을 설치한다(Envoy AI Gateway v1.1.0이 들어간다).
2. `manifests/20-*`를 적용하고 `scripts/epp_count_probe.sh tenant-b sim-fc 3`을 돌린다.

## 2. 환경

| 항목 | 값 |
|---|---|
| 버전 | KServe v0.21.0, Envoy Gateway v1.8.1, Envoy AI Gateway v1.1.0, llm-d-router EPP v0.10.0 |
| 관련 설정 | KServe가 테넌트마다 만드는 HTTPRoute 1개(규칙 12개, 그중 InferencePool로 가는 match 16개) |
| 실행 위치 | Windows 11 PC의 Docker Desktop(WSL2) 위 kind 단일 노드 |

## 3. 가설

| # | 가설 | 그렇게 생각한 근거 | 확인 방법 | 결과 |
|---|---|---|---|---|
| 1 | 클라이언트나 Envoy가 요청을 재시도해서 실제로 여러 번 보냈다 | 카운터가 보낸 요청 수보다 많이 올랐다 | 모델 서버의 `vllm:request_success_total` 증가분 | 배제. 요청 하나에 1씩 올랐다 |
| 2 | Prometheus가 같은 EPP를 여러 job으로 수집해서 합계가 부풀었다 | 합계 쿼리를 썼다 | EPP Pod의 `/metrics`를 직접 읽음 | 배제. Prometheus를 거치지 않아도 16씩 올랐다 |
| 3 | flow control 큐에서 다시 넣기(requeue)를 하며 여러 번 셌다 | B에서 처음 보였다 | Pod가 이미 떠 있어 큐를 거치지 않는 요청(req=2, 3)의 증가분 | 배제. 큐를 거치지 않아도 16이었다 |
| 4 | Envoy가 요청 하나에 EPP ext_proc를 여러 번 부른다 | EPP 로그의 "EPP received request"도 요청당 16줄이었다 | Envoy config_dump의 리스너 http_filters, AI Gateway 소스 | 확인 |

## 4. 원인

게이트웨이 리스너의 http_filters에 같은 InferencePool의 endpointpicker ext_proc 필터가 풀마다 16개씩 들어가 있었다(`envoy-http-filters.txt`, 리스너 전체 34개). 16은 KServe가 만든 HTTPRoute에서 InferencePool로 가는 match 수와 같다(`httproute-matches.txt`). Envoy는 요청 하나를 필터 체인 순서대로 통과시키므로, 같은 EPP를 16번 거친다.

필터를 넣는 것은 Envoy AI Gateway의 확장 서버다. v1.1.0 `internal/extensionserver/post_translate_modify.go`에서 두 곳이 겹쳐 중복이 생긴다.

- 591행: 리스너에 붙은 라우트의 match마다 그 match가 가리키는 풀을 `listenerToInferencePools[listener]`에 append한다. 같은 풀이 match 수만큼 들어간다.
- 656~669행: 풀마다 필터를 만들기 전에 이미 있는지 검사하는데, 검사 대상은 리스너에 원래 있던 `httpConManager.HttpFilters`뿐이다. 이번 루프에서 새로 만든 `poolFilters`는 보지 않으므로 중복이 그대로 붙는다.

v1.2.1에도 중복 제거가 없다. v1.3.0의 `internal/extensionserver/inferencepool.go` 756~774행은 "a pool reached by several matches appears several times"라는 주석과 함께 필터 이름으로 중복을 거른다. 이 변경은 가중치 라우팅 기능 PR(theagentrouter/agent-router#2887, 2026-11-17 머지)에 함께 들어왔다. 같은 증상을 보고한 이슈는 찾지 못했다(2026-12-08, agent-router 저장소 검색). Envoy AI Gateway 저장소는 `envoyproxy/ai-gateway`에서 `theagentrouter/agent-router`로 옮겨졌다.

KServe v0.21.0 설치 스크립트는 `ENVOY_AI_GATEWAY_VERSION=v1.1.0`으로 고정한다. KServe master의 `kserve-deps.env`는 이미 `v1.3.0`이고, Envoy Gateway는 v1.8.1 그대로다.

영향:

- EPP가 내보내는 요청 관련 메트릭이 요청 수의 16배가 된다. B의 KEDA 트리거에 들어간 `rate(llm_d_epp_request_total)`이 부풀어, 큐가 빈 뒤에도 1분 가까이 목표값 2를 넘었다. B 과잉 확장의 원인 중 하나다(나머지는 큐 크기, [ADR-0002](../adr/0002-hold-requests-in-epp-queue-at-zero.md) 5절).
- A의 503 응답은 `llm_d_epp_request_total`에 잡히지 않아 이 영향이 겉으로 드러나지 않았다.
- 요청마다 EPP gRPC를 16번 오간다. 이 지연은 따로 재지 않았다.

## 5. 해결

| 대안 | 장점 | 단점 | 선택 |
|---|---|---|---|
| Envoy AI Gateway를 v1.3.0으로 올린다 | upstream에서 고친 버전이고, KServe master가 같은 조합(AI Gateway v1.3.0, Envoy Gateway v1.8.1)을 쓴다 | KServe v0.21.0이 검증한 버전에서 벗어난다. v1.3.0 릴리스 노트에 Go API와 일부 provider 변환의 호환성 변경이 있다(이 구성은 쓰지 않는다) | 선택 |
| 트리거 쿼리에서 16으로 나눈다 | 클러스터를 건드리지 않는다 | 배수가 라우트 match 수에 따라 달라진다. EPP 왕복 16번은 그대로다 | |
| HTTPRoute match를 줄인다 | 원인 쪽을 줄인다 | 라우트는 KServe 컨트롤러가 만든다 | |

KServe master의 `hack/setup/infra/manage.envoy-ai-gateway-helm.sh`와 같은 방식으로 올렸다. v1.3.0의 inference pool 애드온 값은 Envoy Gateway를 `GatewayNamespace` 배포 모드로 바꾸므로, master 스크립트처럼 `ControllerNamespace`로 되돌리는 `--set`을 붙였다.

```bash
helm upgrade -i eg oci://docker.io/envoyproxy/gateway-helm --version v1.8.1 -n envoy-gateway-system --skip-crds \
  -f https://raw.githubusercontent.com/envoyproxy/ai-gateway/v1.3.0/manifests/envoy-gateway-values.yaml \
  -f https://raw.githubusercontent.com/envoyproxy/ai-gateway/v1.3.0/examples/inference-pool/envoy-gateway-values-addon.yaml \
  --set config.envoyGateway.provider.kubernetes.deploy.type=ControllerNamespace --wait
helm upgrade -i aieg-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm --version v1.3.0 -n envoy-ai-gateway-system
helm upgrade -i aieg oci://docker.io/envoyproxy/ai-gateway-helm --version v1.3.0 -n envoy-ai-gateway-system
```

## 6. 검증

검증한 것:

- 올린 뒤 리스너 http_filters는 34개에서 4개가 됐고, 풀마다 ext_proc 필터가 1개다(`envoy-http-filters-aigw-v1.3.0.txt`).
- 같은 스크립트로 다시 재니 요청 하나에 EPP 카운터, 모델 서버 성공 수, EPP 로그가 모두 1씩 늘었다. B는 3회 모두 1 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/probe-tenant-b-aigw-v1.3.0.txt :: /req=1 code=200 epp_request_total_delta=(\d+)/ --> / 1 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/probe-tenant-b-aigw-v1.3.0.txt :: /req=2 code=200 epp_request_total_delta=(\d+)/ --> / 1 <!-- src: ../../results/2026-12-08-epp-duplicate-extproc/probe-tenant-b-aigw-v1.3.0.txt :: /req=3 code=200 epp_request_total_delta=(\d+)/ -->이다. A는 0개일 때의 503 두 건이 0, 그 뒤 200 두 건이 1이었다(`probe-tenant-a-aigw-v1.3.0.txt`).
- A/B 깨우기를 5회씩 다시 쟀다(`results/2026-12-08-aigw-v1.3.0/`). B의 `rate(llm_d_epp_request_total[1m])` 최대값은 회차마다 0.200~0.264로, 올리기 전(startupProbe 1s 조건 2.13~4.80, 수집 5s 조건 4.95~6.41)보다 크게 낮아졌다(`results/2026-12-08-aigw-v1.3.0/prometheus-B-per-run.txt`, `prometheus-B-before-upgrade.txt`). B가 3개까지 늘어난 것은 5회 중 1회였다. 그 회차의 rate 최대값은 0.237로 목표 2에 못 미쳤고, HPA가 3개로 올린 02:40:05 무렵 큐 샘플은 9였으므로 큐 크기 때문으로 본다(ADR-0002 5절).

검증하지 못한 것:

- EPP를 16번 오가던 것이 첫 응답 지연에 얼마나 더해졌는지. 올린 뒤 A/B의 첫 200 시간이 바뀌었지만 KEDA 감지 시점의 차이가 섞여 있어 이 효과만 떼어 내지 못했다.
- `llm_d_epp_request_total` 말고 다른 EPP 메트릭(지연 히스토그램 등)이 얼마나 부풀었는지.
- 올리기 전 A에서 200 응답의 증가분. 2026-12-08에 직접 읽어 16을 봤지만 파일로 남기지 못했다.

## 7. 재발 방지

- README의 재현 절차에 AI Gateway v1.3.0으로 올리는 단계를 넣었다.
- 클러스터를 새로 만들거나 KServe·AI Gateway 버전을 바꾸면 `scripts/epp_count_probe.sh`로 요청당 증가분이 1인지 먼저 확인한다.
- KServe 버전을 올릴 때는 그 버전 설치 스크립트의 `ENVOY_AI_GATEWAY_VERSION`을 확인한다. v1.3.0 미만이면 같은 문제가 생긴다.

## 8. 참고 문서

| 문서 | 링크 | 무엇을 확인했는가 |
|---|---|---|
| AI Gateway v1.1.0 확장 서버 | https://github.com/theagentrouter/agent-router/blob/v1.1.0/internal/extensionserver/post_translate_modify.go | match마다 풀을 append하고, 새로 만든 필터끼리는 중복 검사하지 않음 |
| AI Gateway v1.3.0 확장 서버 | https://github.com/theagentrouter/agent-router/blob/v1.3.0/internal/extensionserver/inferencepool.go | 필터 이름으로 중복 제거 |
| theagentrouter/agent-router#2887 | https://github.com/theagentrouter/agent-router/pull/2887 | 중복 제거가 들어온 PR과 머지 날짜 |
| KServe v0.21.0 설치 스크립트 | https://github.com/kserve/kserve/blob/master/install/v0.21.0/llmisvc-dependency-install.sh | AI Gateway v1.1.0 고정 |
| KServe master 의존성 버전 | https://github.com/kserve/kserve/blob/master/kserve-deps.env | AI Gateway v1.3.0, Envoy Gateway v1.8.1 |
| KServe master AI Gateway 설치 | https://github.com/kserve/kserve/blob/master/hack/setup/infra/manage.envoy-ai-gateway-helm.sh | `ControllerNamespace` 덮어쓰기 |
