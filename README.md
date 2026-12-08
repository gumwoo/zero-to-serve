# zero-to-serve

쿠버네티스에서 LLM 엔드포인트를 쓰지 않을 때 0개로 줄였다가 요청이 오면 다시 띄우는 멀티테넌트 추론 플랫폼을 오픈소스 조합(KServe, llm-d, KEDA, Kueue)으로 구성하고, 그 과정에서 생기는 문제를 재현하고 측정한 기록이다.

지금은 GPU 없이 kind 단일 노드에서 llm-d-inference-sim으로 제어 경로만 검증한 단계다. 실제 GPU(RTX 4070 Laptop 8GB)에서 vLLM으로 재는 일은 아직 하지 않았다.

## 0개에서 첫 응답까지 얼마나 걸리고, 그동안 요청은 어떻게 되나

KServe v0.21의 `LLMInferenceService`는 KEDA로 0개까지 줄일 수 있다. KServe e2e 테스트(`test_llm_autoscaling_direct_keda_scale_to_zero`)는 llm-d EPP의 요청 비율로 깨우고, 0개일 때 들어온 요청은 실패한다고 전제한다. 테스트 주석에도 "KEDA has no request-buffering activator like Knative"라고 적혀 있다.

그래서 두 구성을 같은 클러스터에 올려 비교했다.

- A는 KServe e2e와 같은 방식이다. KEDA가 `rate(llm_d_epp_request_total + llm_d_epp_request_error_total [1m])`를 보고 깨운다.
- B는 EPP의 flow control을 켜서 엔드포인트가 0개일 때 요청을 큐에 붙잡아 두고, 큐에 쌓인 요청 수(`llm_d_epp_flow_control_queue_size`)로 깨운다. llm-d-router v0.10.0 코드에도 빈 풀일 때 큐가 "scale-from-zero waiting room" 역할을 한다고 적혀 있다.

클라이언트는 1초마다 요청을 하나씩 병렬로 보내고, 첫 200이 오면 멈춘다. 회차마다 0개로 완전히 내려간 것을 확인하고 40초를 더 기다린 뒤 시작했다. KEDA pollingInterval은 5초, maxReplicas는 3이다.

| EPP 수집 간격 | 구성 | 첫 200까지 (회차별) | 그 전에 실패한 요청 | 요청 시작 → Pod 생성 | Pod 생성 → Ready |
|---|---|---|---|---|---|
| 30s | A | 36.4 / 27.3 / 28.3s | 503 36 / 27 / 28건 | 26 / 15 / 16s | 10 / 11 / 13s |
| 30s | B | 39.7 / 37.3 / 36.3s | 0건 | 27 / 26 / 25s | 12 / 11 / 11s |
| 5s | A | 16.2 / 18.2 / 18.2s | 503 16 / 18 / 18건 | 4 / 6 / 6s | 12 / 11 / 11s |
| 5s | B | 17.8 / 22.0 / 16.2s | 0건 | 6 / 8 / 6s | 11 / 14 / 11s |
| 5s, startupProbe 1s | A | 21.3 / 9.1 / 7.2s | 503 21 / 9 / 7건 | 5 / 7 / 4s | 16 / 1 / 2s |
| 5s, startupProbe 1s | B | 14.4 / 9.1 / 6.8s | 0건 | 5 / 6 / 5s | 8 / 3 / 2s |
| 5s, startupProbe 1s, AI Gateway v1.3.0 | A | 4.1 / 10.1 / 8.1 / 4.0 / 7.1s | 503 4 / 10 / 8 / 4 / 7건 | 2 / 6 / 5 / 2 / 5s | 2 / 2 / 2 / 1 / 1s |
| 5s, startupProbe 1s, AI Gateway v1.3.0 | B | 12.5 / 10.6 / 11.3 / 14.1 / 12.8s | 0건 | 10 / 8 / 9 / 12 / 9s | 2 / 2 / 2 / 2 / 4s |
| 위 조건, B 트리거 분리 | B | 10.4 / 15.9 / 10.9 / 10.4 / 9.7 / 10.2 / 7.1 / 5.8 / 6.5 / 3.2s | 0건 | 8 / 12 / 9 / 8 / 8 / 8 / 5 / 4 / 5 / 1s | 2 / 4 / 2 / 2 / 2 / 2 / 2 / 2 / 2 / 2s |

B는 깨어나는 동안의 실패를 없앴다. 붙잡혀 있던 요청은 Pod가 Ready가 되고 1초 안에 처리됐다. 대신 첫 요청은 그동안 응답 없이 기다린다. 30s 간격에서는 36~40초였고, 이보다 timeout이 짧은 클라이언트라면 결국 실패로 바뀐다.

처음에는 B가 감지도 빠를 거라고 예상했는데, 30s 간격에서는 오히려 몇 초 느렸다. Prometheus에 신호가 처음 잡힌 시각과 Pod 생성 시각을 맞춰 보니, 두 구성 모두 다음 수집이 일어난 뒤 3~5초 안에 Pod가 생겼다. 감지 시간은 트리거 종류와 상관없이 다음 수집까지 남은 시간(0~30초)으로 정해졌다. B 회차들은 우연히 매번 tenant-b EPP 수집 직후에 시작해서 22~24초를 기다렸다.

그래서 EPP를 수집하는 job의 간격만 5s로 줄였다(`manifests/prometheus/`). 요청 시작에서 Pod 생성까지가 4~8초로 줄었고, 첫 200까지도 A는 16~18초, B는 16~22초가 됐다. 이제 가장 긴 구간은 Pod 생성에서 Ready까지의 11~14초였다.

시뮬레이터는 컨테이너가 시작되고 10ms 안에 포트를 열고 `/health`도 바로 200을 돌려준다. 그런데도 Ready까지 10초가 걸린 것은 KServe 프리셋의 startupProbe 때문이었다. v0.21.0의 `config-llm-template.yaml`은 메인 컨테이너에 `periodSeconds: 10`, `failureThreshold: 60`인 startupProbe를 넣는다(kserve/kserve#5062에서 들어왔다). kubelet v1.37.0의 probe worker는 처음 돌 때 컨테이너가 아직 만들어지지 않았으면 결과 없이 다음 주기를 기다린다(`pkg/kubelet/prober/worker.go`). 컨테이너가 시작됐을 때 probe를 바로 다시 돌려 주는 수동 트리거는 readiness probe에만 있다(`prober_manager.go`의 `UpdatePodStatus`). 그래서 startup probe는 Pod가 추가되고 한 주기가 지나서야 처음 성공하고, 그 전에는 readiness probe가 아예 돌지 않는다. #5062 본문은 빨리 뜨는 모델은 `/health`가 성공하면 바로 넘어간다고 설명하지만, 실제로는 이 동작 때문에 최대 한 주기를 더 기다린다.

이를 확인하려고 KServe가 만든 Deployment를 복사해 startupProbe만 바꾼 세 가지 버전을 각각 3번씩 띄웠다(`results/2026-12-08-startupprobe-controlled/`). 컨테이너 시작에서 Ready까지 걸린 시간은 KServe 기본값(10s 주기)일 때 10 / 10 / 10초, 1s 주기일 때 0 / 1 / 1초, startupProbe가 없을 때 1 / 0 / 0초였다.

`LLMInferenceService` spec에서 startupProbe를 `periodSeconds: 1`, `failureThreshold: 600`으로 덮어쓰면, 프리셋과 병합된 뒤에도 그 값이 Deployment까지 들어간다. 기다려 주는 시간은 10분으로 그대로다. 이렇게 바꾸고 같은 비교를 다시 돌린 결과가 표의 마지막 두 줄이다. run2와 run3에서는 Pod 생성에서 Ready까지 1~3초로 줄었고, 첫 200까지는 A가 9.1 / 7.2초, B가 9.1 / 6.8초였다. run1은 A 21.3초, B 14.4초로 오히려 길었다. 이번에는 probe가 아니라 sandbox 생성에서 늦어졌다. A는 containerd의 `RunPodSandbox`가 11.5초 걸렸고, B는 Pod가 생긴 뒤 kubelet이 sandbox를 요청하기까지 5초가 걸렸다. 다른 회차에서는 0.2~0.5초였다. run1 직전에 llmisvc 컨트롤러가 리더 lease를 잃고 재시작했고, 그 뒤 Deployment가 새 ReplicaSet으로 바뀌었다. 이것과 관계가 있는지는 확인하지 못했다. 컨테이너 시작에서 Ready까지만 보면 run1도 A 3초, B 0초였다.

실제 vLLM이라면 가중치 로드와 CUDA graph 캡처가 끝난 뒤에도 0~10초가 더 붙을 것으로 예상하지만, GPU에서 재 보지는 않았다.

5s 간격에서 B는 세 번 모두 Pod를 3개까지 늘렸다. 같은 부하에서 A는 1개에서 멈췄고, 초당 1건이라 1개면 충분했다. 처음에는 깨어나는 동안 쌓인 대기 요청이 큐 크기 메트릭에 잡혀 HPA 목표값 2를 넘었기 때문이라고 봤는데, 원인을 따라가 보니 하나가 더 있었다. 요청을 하나씩 보내며 EPP의 `/metrics`를 직접 읽자 요청 하나에 `llm_d_epp_request_total`이 16씩 올랐다. KServe v0.21.0 설치 스크립트가 넣는 Envoy AI Gateway v1.1.0이 같은 EPP ext_proc 필터를 route match 수(16개)만큼 리스너에 붙여서, 요청 하나가 EPP를 16번 거쳤다. 그래서 트리거에 더한 요청 rate가 16배로 부풀어, 큐가 빈 뒤에도 1분 가까이 목표값을 넘었다([TS-0002](docs/troubleshooting/TS-0002-epp-extproc-filter-duplicated.md)).

AI Gateway를 이 문제가 고쳐진 v1.3.0(KServe master가 쓰는 버전)으로 올리자 과잉 확장은 5회 중 1회로 줄었다. 남은 1회는 큐 때문이었다. KEDA가 0에서 1로 올린 직후 HPA가 계산할 때 대기 요청 9건이 아직 큐에 남아 있었다. 그래서 B의 트리거를 둘로 나눴다. 큐 크기는 깨우는 데만 쓰고(목표값을 아주 크게 줘서 Pod 수 계산에 끼지 않게 했다), Pod 수는 A와 같은 요청 rate로 정한다. 나눈 뒤 10회 중 9회는 큐가 최대 14까지 차도 1개에서 멈췄다. 나머지 1회는 직전 과잉 확장에서 5분이 지나지 않아, HPA가 scale-down 안정화 창(기본 5분)에 남은 권고값 3으로 다시 띄운 것이다. KEDA가 0으로 내린 동안에는 HPA가 계산을 쉬어 이 기록이 지워지지 않는다. 실제 부하로 3개까지 늘린 뒤 0이 되고 30초 만에 요청 4개로 깨우자 3개로 떴고, 5분이 지난 뒤 깨우자 1개로 떴다(`results/2026-12-08-hpa-stabilization/`). 부하가 끝나고 몇 분 안에 다시 들어오는 요청은 그만큼 GPU를 더 잡는다는 뜻이다. 자세한 내용과 회차별 값은 [ADR-0002](docs/adr/0002-hold-requests-in-epp-queue-at-zero.md) 5절에 있다. GPU였다면 과잉 확장 한 번마다 필요 없는 콜드스타트가 두 번 더 일어나고, 빈 GPU를 빌려 쓰던 잡도 그만큼 밀려났을 것이다.

이 안정화 창은 HPA `behavior`로 줄일 수 있어야 하는데, KServe v0.21.0에서는 `LLMInferenceService`로 넣을 수 없었다(아래 upstream 문제). 그래서 B는 5분 창을 그대로 둔 채 채택했다.

B가 요청을 붙잡는 동안 EPP 메모리도 쟀다. keda-operator를 멈춰 깨우지 못하게 하고 요청을 한꺼번에 보냈다. 77바이트 본문 1000개를 붙잡자 EPP 고루틴이 163에서 2164로 늘었다. 256KB 본문 300개를 보내자 255개가 큐에 들어가 `maxBytes` 64Mi를 채웠고, 나머지 45개는 바로 503을 받았다. 큐가 가득 찬 동안 EPP RSS는 72MiB에서 530MiB 안팎이 됐고, 깨워서 내보내는 동안 581MiB까지 올랐다. 큐가 센 바이트의 7배 남짓이라, `maxBytes`가 EPP 메모리를 묶어 주지는 않는다. 64KB 본문 200개 케이스는 깨우지 못해 200개 모두 TTL 120초 뒤 503을 받았다. 그 무렵 노드 CPU가 포화돼 Prometheus가 probe에 실패하다 재시작됐는데, 이것이 원인이라는 것은 시각으로 추정했을 뿐이다. 어느 쪽이든 B를 깨우는 신호는 Prometheus 쿼리라서, Prometheus가 응답하지 못하면 붙잡힌 요청은 TTL까지 기다리다 실패한다(`results/2026-12-08-epp-queue-memory/`).

표에서 "AI Gateway v1.3.0"이 붙지 않은 줄은 KServe 설치 스크립트가 넣은 v1.1.0에서 쟀다. 그때는 요청마다 EPP를 16번 거쳤으므로 첫 200까지의 시간에도 그만큼의 지연이 섞여 있을 수 있다(따로 재지 않았다). v1.3.0으로 올린 뒤에는 요청 시작부터 Pod 생성까지 A가 2~6초, B가 8~12초로 벌어졌는데, KEDA 폴링 시점과 Prometheus 수집 시점이 어긋난 결과로 추정할 뿐 확인하지 못했다. 원자료는 `results/` 아래 `2026-12-08-epp-scrape-30s/`, `2026-12-08-epp-scrape-5s/`, `2026-12-08-startupprobe-1s/`, `2026-12-08-startupprobe-controlled/`, `2026-12-08-epp-duplicate-extproc/`, `2026-12-08-aigw-v1.3.0/`, `2026-12-08-split-triggers/`, `2026-12-08-hpa-stabilization/`, `2026-12-08-epp-queue-memory/`, `2026-12-08-hpa-behavior-blocked/`에 있다. 회차가 적어 평균은 내지 않았다. Windows 호스트와 Docker VM 사이에 1초 안팎의 시계 차이가 있을 수 있다.

## RAM 16GB PC에서 이 구성이 도는가

Docker Desktop의 WSL2 VM은 별도 설정이 없으면 호스트 메모리의 절반을 쓴다. 이 PC에서는 7.65GiB였다. KServe가 제공하는 v0.21.0 설치 스크립트(llmisvc 의존성, 컨트롤러, Prometheus·KEDA·WVA)를 차례로 실행하고, Kueue v0.21.0과 시뮬레이터 하나를 올렸다. 그 상태에서 kind 노드는 4.16GiB를 썼다(`docker stats`). 빈 클러스터는 683MiB였다.

컨테이너별로 나눠 보면(`scripts/measure.py`, `crictl stats` working set) kube-apiserver가 1.9~2.1GiB로 대부분을 차지했다. 컨트롤러들은 각각 20~110MiB, Prometheus는 220MiB 남짓이었다. CRD가 53개에서 64개로 늘 때 apiserver 메모리는 오히려 줄어서, CRD 수만으로는 설명되지 않는다.

메모리보다 먼저 문제가 된 것은 control plane 지연이었다. 설치 중 etcd의 apply가 166~214ms까지 걸렸고(경고 기준 100ms), controller-manager, scheduler, keda-operator, envoy-gateway가 리더 lease를 갱신하지 못해 재시작했다. 디스크 I/O 때문인지 CPU 경합 때문인지는 아직 가려내지 못했다. 이 문제는 KEDA operator가 리더를 잃었을 때 깨우기가 얼마나 늦어지는지를 확인하는 실험으로 이어갈 수 있다.

## 하다가 걸린 upstream 문제

- KServe v0.21.0 `llmisvc-full-install-with-manifests.sh`가 exit 1로 끝난다. 번들된 `kserve-config-sglang-template`이 제거된 필드 `.Spec.TrustRemoteCode`를 참조해서 웹훅이 거부한다. 이미 보고된 kserve/kserve#6501을 재현한 것이고, 수정 PR #6502·#6537이 열려 있다.
- `llmisvc-autoscaling-keda-dependency-install.sh`는 설치를 끝낸 뒤 `tmp_overlay: unbound variable`로 exit 1을 낸다. WVA 설치 함수 안에서 건 `trap 'rm -rf "$tmp_overlay"' RETURN`이 함수가 끝난 뒤에도 남아 있다가, 다음 함수가 return할 때 다시 실행되기 때문이다. 이때는 `local` 변수가 이미 사라져 `set -u`에 걸린다. 같은 내용의 이슈는 찾지 못했다.
- KServe 프리셋의 preStop은 `/bin/sleep 15`인데 llm-d-inference-sim 이미지에는 `/bin/sleep`이 없다. 그래서 스케일 다운 때마다 `FailedPreStopHook`이 나고, drain 대기 없이 바로 종료된다.
- KServe 프리셋 startupProbe가 `periodSeconds: 10`이라 서버가 이미 응답하고 있어도 Ready가 10초 가까이 늦는다(위 설명). 같은 내용의 이슈는 찾지 못했다. probe 병합과 관련된 이슈로는 kserve/kserve#6379가 열려 있지만 핸들러 종류가 바뀔 때의 문제라 이것과는 다르다.
- KServe v0.21.0 설치 스크립트가 고정한 Envoy AI Gateway v1.1.0은 InferencePool ext_proc 필터를 route match마다 중복으로 넣는다. 이 클러스터에서는 풀마다 16개가 붙어 요청 하나가 EPP를 16번 거치고, EPP 요청 메트릭도 16배가 됐다. AI Gateway v1.3.0에서 고쳐졌고(theagentrouter/agent-router#2887), KServe master는 이미 v1.3.0을 쓴다([TS-0002](docs/troubleshooting/TS-0002-epp-extproc-filter-duplicated.md)).
- KServe v0.21.0 `LLMInferenceService` CRD의 CEL 규칙이 `has()` 없이 `spec.scaling.keda.advanced.horizontalPodAutoscalerConfig.name`을 읽는다. 그래서 `horizontalPodAutoscalerConfig`에 name 없이 `behavior`만 넣으면 "no such key"로 거부된다. `name: ""`을 넣으면 admission은 통과하지만 컨트롤러가 프리셋을 합친 뒤 다시 검증하다 실패해 `Ready=False`(`InvalidRenderedConfig`)가 된다. 결과적으로 HPA `behavior`를 설정할 방법이 없다. kserve/kserve#6715로 보고돼 있고 수정 PR #6716이 열려 있다(`results/2026-12-08-hpa-behavior-blocked/notes.txt`).
- 0개로 줄어든 상태에서도 `LLMInferenceService`는 `Ready=True`, `MainWorkloadReady=True`를 보고한다. 의도된 동작인지는 확인하지 못했다.

## 재현

kind 클러스터를 만들고, KServe 설치 스크립트를 kind 네트워크에 붙인 리눅스 컨테이너에서 실행했다. Windows의 Git Bash에서는 스크립트가 리눅스 바이너리를 내려받으려 해서 이렇게 했다.

```bash
kind create cluster --name llmisvc
kind get kubeconfig --name llmisvc --internal > work/kubeconfig
docker run -d --name kserve-installer --network kind -v "$PWD/work:/work" debian:bookworm sleep infinity
# https://github.com/kserve/kserve/tree/v0.21.0/install/v0.21.0 의 스크립트를 work/ 에 받아 둔다
docker exec kserve-installer bash /work/run.sh /work/llmisvc-full-install-with-manifests.sh
docker exec kserve-installer bash /work/run.sh /work/llmisvc-autoscaling-keda-dependency-install.sh
kubectl apply --server-side -f https://github.com/kubernetes-sigs/kueue/releases/download/v0.21.0/manifests.yaml
```

`scripts/run.sh`는 kubectl을 설치하고 `PLATFORM=kubernetes`로 스크립트를 실행하는 래퍼다. 설치가 끝나면 Envoy AI Gateway를 v1.3.0으로 올린다(명령은 [TS-0002](docs/troubleshooting/TS-0002-epp-extproc-filter-duplicated.md) 5절). 그다음 `manifests/`를 번호 순서대로 적용하고, `scripts/epp_count_probe.sh`로 요청 하나에 EPP 카운터가 1씩 오르는지 확인한 뒤 비교를 돌린다.

```bash
kubectl apply -f manifests/10-variant-a-keda-request-rate.yaml -f manifests/20-variant-b-flowcontrol-queue.yaml
scripts/epp_count_probe.sh tenant-b sim-fc 3
scripts/compare.sh results/my-run "" 28590 3
```

수집 간격 실험을 하려면 Prometheus의 additionalScrapeConfigs secret(`prometheus-kube-prometheus-prometheus-scrape-confg`)을 `manifests/prometheus/additional-scrape-configs-epp-5s.yaml` 내용으로 바꾼다. 같은 job으로 수집되는 cert-manager와 envoy-gateway도 함께 5s가 된다.

## 설계 결정과 원인 추적 기록

왜 이 조합을 골랐는지는 [ADR-0001](docs/adr/0001-kserve-llmisvc-with-llm-d.md)에, 0개일 때 요청을 어떻게 다룰지는 [ADR-0002](docs/adr/0002-hold-requests-in-epp-queue-at-zero.md)에 있다. Ready 10초의 원인을 찾은 과정은 [TS-0001](docs/troubleshooting/TS-0001-startupprobe-delays-ready.md)에, EPP 요청 카운터가 16배로 오른 원인은 [TS-0002](docs/troubleshooting/TS-0002-epp-extproc-filter-duplicated.md)에 있다. 목록은 [`docs/adr/`](docs/adr/README.md)와 [`docs/troubleshooting/`](docs/troubleshooting/README.md)에 있다.

## 다음에 볼 것

같은 실험을 노트북 GPU의 vLLM으로 옮겨, 가중치 로드와 CUDA graph 캡처가 얼마나 더해지는지, 그동안 붙잡힌 요청이 `defaultRequestTTL` 120초와 클라이언트 timeout 안에 처리되는지를 볼 생각이다. kserve/kserve#6716이 들어간 KServe가 나오면 scale-down 안정화 창을 줄여 재기동 문제와 축소 출렁임을 다시 잰다. KServe에 Kueue 연동(`spec.suspend`, kserve/kserve#6191·#6192·#6753)이 들어오면 테넌트 쿼터 실험도 붙인다.
