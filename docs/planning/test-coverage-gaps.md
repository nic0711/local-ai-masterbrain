# Test-Coverage-Luecken (Phase 1)

> Dieses Dokument macht bekannte Test-Luecken sichtbar, statt sie stillschweigend
> zu uebergehen oder als "getestet" darzustellen.

## `ocr-service` und `tts-service`: entfernt (2026-12)

Beide Services samt Tests und CI-Jobs wurden im Stack-Review entfernt
(`docs/planning/stack-review-2026-12.md`). OCR läuft über `python-nlp-service`
(Ollama `glm-ocr`), TTS über ComfyUI auf dem Host. Die frühere Test-Lückenliste
für beide Services ist damit gegenstandslos; `python-nlp-service` und
`auth-gateway` behalten ihre Unit-Tests (`test-presence-check` in CI).
