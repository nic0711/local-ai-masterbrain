# Deaktivierte n8n-Workflows

Diese Exporte sind bewusst nicht mehr Teil des Standard-Imports. Sie bleiben
im Repo, bis Wolf die endgültige Entfernung bestätigt (Stack-Review
2026-12-23, `docs/planning/stack-review-2026-12.md`).

| Datei | Grund der Deaktivierung | Ersatz |
|---|---|---|
| `pdf-ocr-subflow.json` | Funktionsgleich zu `pdf-smart-processing-subflow`; keine Workflow-Referenz darauf im Repo. Ruft `http://localhost:8002` auf, im n8n-Container nicht erreichbar. | `pdf-smart-processing-subflow.json` |
| `pdf-invoice-processing-workflow.json` | Code-Nodes nutzen `fs`/`child_process`/`pdftotext`. `NODE_FUNCTION_ALLOW_BUILTIN` im Stack erlaubt nur `http,https,crypto,url`, im Runner-Image gibt es kein `pdftotext`, und `/app/ocr_storage/input` ist in n8n nicht gemountet. Zusätzlich `http://localhost:8002`. | `pdf-smart-processing-subflow.json` (ein Aufruf je PDF, Ordner-Schleife bei Bedarf im Aufrufer) |

Reaktivieren: Datei zurück nach `n8n-tool-workflows/` verschieben und in n8n
importieren. Voraussetzungen oben beheben, sonst läuft der Workflow nicht.
