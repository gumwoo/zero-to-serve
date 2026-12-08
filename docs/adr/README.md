# ADR 목록

새 결정은 `0000-template.md`를 복사해 다음 번호로 쓴다. 채택한 ADR은 고치지 않고 새 ADR로 대체한다.

| 번호 | 제목 | 상태 |
|---|---|---|
| [0001](0001-kserve-llmisvc-with-llm-d.md) | 서빙 최상단은 KServe `LLMInferenceService`와 llm-d로 한다 | 채택 |
| [0002](0002-hold-requests-in-epp-queue-at-zero.md) | 0개일 때 들어온 요청은 EPP 큐에 붙잡고, 큐 크기로 깨운다 | 제안 |

장애·원인 추적 기록은 [`../troubleshooting/`](../troubleshooting/README.md)에 있다.
