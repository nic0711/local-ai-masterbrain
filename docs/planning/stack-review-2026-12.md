# Stack-Review 2026-12: Inventar, Bewertung, Umbau, Testprotokoll

> **Nachtrag 2026-12-23 (Entscheidung Wolf):** `ocr-service` und `tts-service` wurden anschließend vollständig
> entfernt (Compose, Caddy-Routen, Dashboard, auth-gateway, CI-Jobs, Dependabot, Workflows `tts-*` und
> `ocr-processing-workflow`, Docs 14/18, Verzeichnisse). TTS: ComfyUI lokal auf dem Mac oder wahlweise ElevenLabs
> (extern), siehe `docs/19_on_demand_services.md`. OCR: nur `python-nlp-service` + Ollama `glm-ocr`.
> Damit entfallen die roten Trivy-Checks (`transformers`-CVE) und Issue #206. Die Abschnitte unten beschreiben den
> Zwischenstand (On-Demand) und die Begründung; Tests nach der Entfernung: Abschnitt 3a. Die lokalen Verzeichnisse
> `ocr_storage/`, `tts_storage/` (Modell-Caches, Stimmen) wurden **nicht** gelöscht, nur aus Git entfernt
> (`.gitignore`/`.dockerignore` bleiben). Wegfallende Required-Checks (`trivy-image-ocr-service`,
> `trivy-image-tts-service`) in den Branch-Protection-Regeln prüfen, falls sie dort einzeln eingetragen sind.
> Die offene Prüfung „glm-ocr gegen Tesseract“ (Abschnitt 4, Punkt 2) bleibt bestehen: Tesseract ist nicht mehr
> verfügbar, die Qualität von glm-ocr ist also vor Produktivnutzung auf echten Rechnungen zu verifizieren.

Stand: 2026-12-23. Auftrag: Stack auf Effizienz prüfen, Sinnvolles behalten, Überlappendes
konsolidieren, Überflüssiges zuerst deaktivieren, danach ggf. entfernen; Tests dokumentieren.

Kennzeichnung: **Fakt** (im Repo belegt), **Schluss** (abgeleitet), **Annahme** (nicht verifiziert).

## 1. Inventar (Services aus `docker-compose.yml`, ohne Supabase-Submodul)

| Service | Profil (vorher → nachher) | Memory-Limit | Aufrufer im Repo | Bewertung |
|---|---|---|---|---|
| python-nlp-service | Kern | 900 MB | n8n (Workflows, `depends_on`), Dashboard, Gateway | **behalten**, wird zur Standard-Dokumentenstrecke (NER, PDF-Extraktion, OCR via Ollama `glm-ocr`) |
| ocr-service | Kern → **optional** | 4 GB | Workflow `ocr-processing-workflow`, Caddy `ocr.conf`, Dashboard, Gateway-Health | **deaktiviert (On-Demand)**, Entfernen offen (s. 4) |
| tts-service | Kern → **optional** | 3 GB | Workflows `tts-*`, Caddy `tts.conf`, Dashboard | **deaktiviert (On-Demand)** |
| n8n, n8n-runners | Kern | 1 GB / 512 MB | – | behalten |
| open-webui, qdrant, searxng, grafana, uptime-kuma, caddy, dashboard, auth-gateway, backup-cron | Kern | 128 MB – 2 GB | – | behalten |
| redis (Valkey) | Kern | 256 MB | nur SearXNG (`settings-base.yml`), dort `limiter: false` | **Kandidat**, nicht umgebaut (s. 5) |
| neo4j, crawl4ai | optional | 2 GB / 3 GB | GraphRAG / Scraping | behalten (bereits On-Demand) |
| hermes-*, prometheus-Stack | optional / monitoring | – | – | behalten |
| Supabase-Dienste (edge-functions, imgproxy, pooler, realtime) | Kern | – | s. OPEN_ITEMS §6 | **nicht bewertbar**: Submodul `supabase/` ist im Review-Checkout nicht ausgecheckt (Fakt: `git submodule status` zeigt `-`) |

### n8n-Workflows (`n8n-tool-workflows/`)

| Workflow | Befund | Maßnahme |
|---|---|---|
| `pdf-smart-processing-subflow` | rief `host.docker.internal:8002`; Verbindungen per Node-ID | **neu gebaut**: ein Aufruf `python-nlp-service:5000/pdf/extract` → Ollama → Normalisierung |
| `pdf-ocr-subflow` | Duplikat des Smart-Subflows, nicht referenziert, `localhost:8002` | **deaktiviert** (`_deaktiviert/`) |
| `pdf-invoice-processing-workflow` | `fs`/`child_process`/`pdftotext` im Code-Node; `NODE_FUNCTION_ALLOW_BUILTIN` erlaubt nur `http,https,crypto,url`; Pfad `/app/ocr_storage/input` nicht in n8n gemountet; `localhost:8002` | **deaktiviert** (`_deaktiviert/`) |
| `ocr-processing-workflow` | `localhost:8002`; Verbindungen per Node-ID | URL → `ocr-service:8002`, Verbindungen repariert; braucht den On-Demand-Service |
| `system-overview-workflow` | `localhost:8002`, `localhost:7474/db/data/`; Verbindungen per ID | URLs → Servicenamen, OCR/Neo4j-Check `continueOnFail`, Verbindungen repariert; `localhost:54321` (Supabase) unverändert |
| `web-scraping-to-vector-workflow`, `scraping-configurator` | Verbindungen bzw. `$('…')` per ID | repariert |
| `api-health-reference` | `python-nlp-service:8001` (Dienst lauscht auf 5000) | auf 5000 korrigiert |

**Fakt:** `ocr-service` ist nur per `expose` im Compose-Netz erreichbar (kein `ports:`), daher
funktionierten `localhost:8002` und `host.docker.internal:8002` aus dem n8n-Container nie.
**Schluss:** Die vier OCR-Workflows waren in dieser Form nicht lauffähig. Eine Execution-Historie
war aus dem Repo nicht einsehbar (**offene Prüfung**, s. 4, Punkt 1).
**Fakt:** n8n erwartet in `connections` Node-*Namen*; fünf Exporte nutzten IDs. **Schluss:** Beim Import
fehlen dann alle Kanten.

## 2. Umbau (Commits getrennt)

1. `ocr-service`, `tts-service` → `profiles: [optional]`; auth-gateway (`_CONTROLLABLE`, `_PROFILE_SERVICES`,
   Health-Map), Dashboard-Katalog (`controllable: true`), Makro „Ressourcen sparen“.
2. Workflows konsolidiert, repariert, zwei deaktiviert.
3. Tests, CI-Schritt, Docs.

Ersparnis im Leerlauf (**Schluss**, Limits, keine Messung): bis zu 7 GB Memory-Limit weniger reserviert
(Reservierungen 1,5 GB), zwei Images (torch/transformers, OmniVoice/Whisper) nicht mehr im Standard-Start.
Reale RSS-Werte wurden nicht gemessen (kein laufender Stack im Review).

Rollback: Zeile `profiles: [optional]` bei beiden Services entfernen; Workflows aus `_deaktiviert/` zurück
verschieben; nichts davon berührt Daten oder Volumes (`ocr_storage`, `tts_storage` bleiben).

## 3. Testprotokoll

Ausgeführt am 2026-12-23 im Review-Container (Python 3.13, kein Docker-Daemon).

| Suite | Befehl | Ergebnis |
|---|---|---|
| Stack-Konsistenz (neu) | `pytest tests/ -q` | **127 bestanden** (inkl. `test_start_services.py`) |
| auth-gateway | `cd auth-gateway && pytest -q` | **71 bestanden**, davon 4 neu (ocr/tts: 409-Host-Befehl, Start vorhandener Container) |
| python-nlp-service | `NEO4J_AUTH=… pytest -q` | **40 bestanden** (Code unverändert; Regression) |
| Compose-Auflösung | `docker compose config --services` mit Stub für das Supabase-Include | Standard: ohne `ocr-service`/`tts-service`; mit `--profile optional`: beide enthalten |
| Workflow-JSON | in `test_stack_consistency.py` | alle Exporte gültig, Kanten und `$('…')`-Referenzen lösen auf Node-Namen auf, HTTP-Ziele = Servicename + exponierter Port |

Die neuen Tests haben beim ersten Lauf zwei bisher unbekannte Fehler gefunden (`python-nlp-service:8001`,
`$('validate-input')` in `scraping-configurator`), beide behoben.

**Nicht ausgeführt:**

- `ocr-service` (38 Tests) und `tts-service`-Tests: Abhängigkeitsinstallation scheitert im Review-Container
  (`download.pytorch.org` gesperrt). Code beider Services ist unverändert; CI (`ocr-service-unit-tests`,
  `tts-service-unit-tests`) deckt sie ab.
- Docker-Build und Start der Container, Ende-zu-Ende-Lauf der Workflows in einer echten n8n-Instanz.

## 3a. Tests nach Entfernung (2026-12-23)

| Suite | Ergebnis |
|---|---|
| `pytest tests/` | **112 bestanden** (u. a. `test_removed_services_are_gone_everywhere`: keine Reste in Compose, Gateway, Dashboard, aktiven Workflows) |
| `auth-gateway` | **67 bestanden** |
| `docker compose --profile optional config --services` (Supabase-Stub) | gültig, ohne `ocr-service`/`tts-service` |

## 4. Offene Prüfungen (nicht als bestanden zu werten)

1. **Nutzung belegen** (vor jedem Entfernen). In n8n unter Executions je Workflow `ocr-processing-workflow`,
   `pdf-*`, `tts-*` die Läufe der letzten 180 Tage prüfen (Aufbewahrung `EXECUTIONS_DATA_MAX_AGE=4320` h);
   ebenso Caddy-Zugriffe auf `ocr.`/`tts.`-Hostnamen: `docker logs caddy | grep -E 'ocr|tts'`.
2. **glm-ocr gegen Tesseract auf echten Rechnungen.** Vorbereitung: `ollama pull glm-ocr`; 20 repräsentative
   Scan-Rechnungen (Foto, 150/300 dpi, Stempel, Tabellen) sammeln. Je Datei:
   `curl -F file=@r.pdf http://python-nlp-service:5000/pdf/extract` (aus einem Container im Stack-Netz) und
   `docker compose --profile optional up -d ocr-service`, dann `curl -F file=@r.pdf -F engine=tesseract http://ocr-service:8002/ocr/process`.
   Vergleichen: Rechnungsnummer, Datum, Netto/Brutto, IBAN, Positionszeilen (Treffer je Feld, Laufzeit, RAM).
   Kriterium (Vorschlag): glm-ocr ≥ Tesseract bei Pflichtfeldern, sonst `ocr-service` behalten.
3. **Subflow in echter n8n-Instanz:** `pdf-smart-processing-subflow.json` importieren, per „Execute Workflow“ mit
   einem Text-PDF (`needs_ocr=false`) und einem Scan-PDF testen; Erwartung: `processing_metadata.method` =
   `direct_text_extraction` bzw. `ocr_glm`. Binärfeldname im Aufrufer muss `data` sein.
4. **Dashboard/Gateway live:** Admin-Tab: OCR/TTS „Start“ ohne Container → 409-Hinweis mit Host-Befehl;
   nach `docker compose --profile optional up -d ocr-service` Start/Stop per Dashboard.
5. **Messung Ersparnis:** `docker stats --no-stream` vor/nach dem Umbau (Leerlauf-RAM).
6. **TTS-Lizenz:** Modellkarte `k2-fsa/OmniVoice` (und Whisper/Ollama-Modelle) auf Hugging Face prüfen
   (Annahme aus Vorarbeit: CC-BY-NC, **nicht verifiziert**). Bei kommerzieller Nutzung Entscheidung nötig.
7. **TrOCR/Surya (#206):** Entweder reparieren oder beim Entfernen des `ocr-service` mit ADR 0009
   (reduzierte OCR-Engine) zusammenführen.

## 4a. Plattformbewertung: torch-Container auf Docker/macOS (Zielsystem Mac)

**Fakt:** Der Stack läuft auf einem Mac (Ollama liegt auf dem Host, `OLLAMA_HOST=host.docker.internal:11434`).
**Schluss (aus allgemeinem Plattformwissen, im Review nicht gemessen):** Docker Desktop auf macOS führt Container
in einer Linux-VM ohne Zugriff auf Metal/MPS aus. Folgen:

| Komponente | Im Container auf macOS | Besser |
|---|---|---|
| `ocr-service` | torch/transformers (CPU) laden nicht einmal (TrOCR, #206); real aktiv ist nur Tesseract, bezahlt mit 4 GB Limit und großem Image samt wiederkehrender CVE-Funde (`transformers`) | glm-ocr über Ollama (Metal auf dem Host, bereits Standardstrecke); Tesseract bei Bedarf als schlankes Image ohne torch (Tesseract + PyMuPDF) |
| `tts-service` | `TTS_DEVICE=metal` ist im Container wirkungslos, OmniVoice läuft auf CPU (Annahme: deutlich langsamer als MPS) | nativer Host-Prozess (venv, MPS), n8n ruft `host.docker.internal:8003` |

**Empfehlung:** `ocr-service` nach den Prüfungen aus Abschnitt 4 entfernen (nur wenn glm-ocr bei Pflichtfeldern
nicht schlechter ist; sonst auf Tesseract-only-Image reduzieren, ADR 0009). `tts-service` aus Compose nehmen und
nativ auf dem Host betreiben, falls TTS gebraucht wird; die Lizenzprüfung (Punkt 6) bleibt. Der `transformers`-Bump
entfällt damit. Die roten Trivy-Checks beider Images bleiben bis dahin bekannt und unabhängig von PR 249.
Nicht geprüft: MPS-Unterstützung von OmniVoice 0.2.1 auf dem Host (Doku im Repo nennt `TTS_DEVICE=metal`).

## 5. Kandidaten ohne Umbau in diesem Review

| Kandidat | Warum nicht umgesetzt | Verifikation |
|---|---|---|
| `redis` (Valkey) | Nur SearXNG nutzt es; ohne laufendes SearXNG ohne Valkey nicht getestet | SearXNG ohne `redis:`-Block und ohne Service starten, `/search?q=test&format=json` prüfen; Volume `valkey-data` und `backup.sh` anpassen |
| Supabase `edge-functions`, `imgproxy`, `pooler`, `realtime` | Submodul nicht ausgecheckt, Abhängigkeiten (Studio, Storage) nicht prüfbar | siehe OPEN_ITEMS §6; je Dienst Zugriffe/Logs prüfen |
| `uptime-kuma` vs. Blackbox-Exporter | Überlappung vorhanden, Instanz laut OPEN_ITEMS leer; Entscheidung betrifft Monitoring-Konzept | Wolf |
| Entfernen von `ocr-service`/`tts-service` | erst nach Punkt 1/2/6 aus 4 | Wolf |

## 6. Unfertige Branches (Memory `repo-stand`)

`claude/sweet-keller-coj092` (filelock/accelerate in ocr/tts) und `claude/epic-mccarthy-re248j`
(n8n-Workflow-Fix Binärdaten) sind nicht Teil dieses PR. Die Lockfile-Änderungen betreffen genau die
Services, die jetzt On-Demand laufen; beim Mergen sind keine Konflikte mit diesem Umbau zu erwarten
(**Annahme**, nicht geprüft).
