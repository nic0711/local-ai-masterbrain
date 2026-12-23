# 19. On-Demand Service Control

Ressourcenintensive Services starten beim Stack-Boot nicht automatisch. Sie können per Dashboard-Admin-Tab oder n8n-Toolcall auf Abruf gestartet und wieder gestoppt werden.

---

## Optionale Services

| Service | Funktion | Warum optional |
|---|---|---|
| `neo4j` | Knowledge Graph | RAM-intensiv (2 GB Limit), nur für RAG-Workflows |
| `crawl4ai` | Web-Scraping (Chromium) | RAM-intensiv (3 GB Limit), nur für Scraping-Workflows |
| `hermes-gateway`, `hermes-dashboard` | KI-Agent | siehe [docs/21_hermes_agent.md](21_hermes_agent.md) |

**Immer laufend (Kern):** `n8n`, `n8n-runners`, `open-webui`, `qdrant`, `searxng`, `redis`, `python-nlp-service`, `uptime-kuma`, `grafana`, `caddy`, `dashboard` sowie die Supabase-Services.

---

## TTS (kein Container mehr)

Der frühere `tts-service` (OmniVoice) ist seit 2026-12 entfernt. Sprachausgabe wahlweise:

| Weg | Wo | Anbindung aus n8n | Hinweis |
|---|---|---|---|
| ComfyUI (lokal, Standard) | App auf dem Mac (Apple Silicon, Metal) | `http://host.docker.internal:<ComfyUI-Port>` (ComfyUI-Standardport 8188, **Annahme**, in der App prüfen) | Daten bleiben lokal; benötigt ein TTS-fähiges Workflow/Node-Paket in ComfyUI (nicht Teil dieses Repos) |
| ElevenLabs (extern, optional) | Cloud-API | HTTP-Request-Node mit n8n-Credential „Header Auth“ (`xi-api-key`) | Text bzw. Audio verlässt das Gerät; Datenschutz/AVV und Kosten vorab klären |

Beides ist im Repo **nicht vorkonfiguriert**; es gibt keine TTS-Workflows mehr. Anbindung erst bei Bedarf als eigener Workflow.

---

## Technische Umsetzung

### Docker Compose Profile

Die optionalen Services (Tabelle oben) haben `profiles: [optional]` in `docker-compose.yml`. Dadurch werden sie bei `docker compose up -d` (ohne `--profile optional`) übersprungen.

Start eines On-Demand-Services beim ersten Mal (Container existiert noch nicht), z. B. Neo4j:

```bash
docker compose -p localai --profile optional up -d neo4j
```

Danach genügen Dashboard-Admin-Tab, `auth-gateway` oder der n8n-Toolcall (nur `start`/`stop` des vorhandenen Containers). Das Makro „Ressourcen sparen“ stoppt `neo4j` und `crawl4ai`.

`start_services.py --profile none` übergibt kein `--profile optional` → optionale Services bleiben gestoppt.

### auth-gateway: Start nur bestehender Container

auth-gateway steuert Container ausschließlich über das Docker-SDK (start/stop/restart/logs). Docker-CLI und Compose sind seit 2026-11-25 bewusst nicht mehr im Image (wiederkehrende, nicht behebbare Upstream-CVEs in den Go-Binaries; zudem kein Anlegen neuer Container über den Docker-Socket).

1. **Container existiert** (gestoppt): Docker SDK → `container.start()`
2. **Container fehlt** (erster Start): Antwort `409` mit dem einmaligen Host-Befehl, z.B. `docker compose --profile optional up -d neo4j`

---

## Control-Interfaces

### 1. Dashboard (Admin-Tab)

Im Dashboard unter `https://brain.local` → Admin-Tab gibt es ein Service-Control-Panel mit:
- Status-Anzeige (grün = running, grau = stopped/absent)
- Start/Stop-Buttons pro Service
- Macro-Buttons für häufige Kombinationen

### 2. auth-gateway REST API

```bash
TOKEN=<jwt>

# Status aller Services
curl https://brain.local/_control/services/status -H "Authorization: Bearer $TOKEN"

# Einzelnen Service starten
curl -X POST https://brain.local/_control/services/neo4j/start \
  -H "Authorization: Bearer $TOKEN"

# Macro ausführen
curl -X POST https://brain.local/_control/macro/rag-mode \
  -H "Authorization: Bearer $TOKEN"
```

### 3. n8n-Toolcall (KI-Agent)

Workflow: `n8n-tool-workflows/stack-service-control.json`

Der Webhook ist mit zwei unabhängigen Auth-Schichten gesichert:

**Schicht 1 – Webhook-Secret (n8n-nativ, `X-Webhook-Token`)**

Verhindert unauthentifiziertes Probing. Credential anlegen:
n8n → Settings → Credentials → New → „HTTP Header Auth"
- Name: `Service Control Webhook Auth`
- Header Name: `X-Webhook-Token`
- Header Value: `<webhook-secret>` (eigenes Shared Secret)

**Schicht 2 – Caller-JWT-Forwarding**

Der Workflow leitet den `Authorization: Bearer <supabase-jwt>` des Callers direkt an auth-gateway weiter. Auth-gateway validiert diesen JWT selbst. Das Workflow besitzt **kein eigenes privilegiertes Credential** mehr für den auth-gateway-Aufruf → kein Confused Deputy.

```bash
curl -X POST https://n8n.brain.local/webhook/service-control \
  -H "Content-Type: application/json" \
  -H "X-Webhook-Token: <webhook-secret>" \
  -H "Authorization: Bearer <supabase-jwt>" \
  -d '{"service": "neo4j", "action": "start"}'
```

> Die frühere Credential `Auth Gateway JWT` wird nicht mehr benötigt.

---

## Macros

Definiert in `dashboard/macros.json`:

| ID | Label | Aktionen |
|---|---|---|
| `light-mode` | Leicht-Modus | Open WebUI + n8n starten, optionale stoppen |
| `research` | Research-Modus | SearXNG + Crawl4AI + Open WebUI + n8n |
| `rag-mode` | RAG-Modus | Qdrant + Neo4j + NLP + Open WebUI + n8n |
| `save-resources` | Ressourcen sparen | Alle optionalen Services stoppen |
| `restart-core` | Core neustarten | n8n + Open WebUI neu starten |

**Stop-Verhalten:** Wenn ein Container bei einem Stop-Befehl nicht gefunden wird (schon gestoppt/nie gestartet), gilt dies als Erfolg — kein Fehler.

---

## Erster Start eines optionalen Service

Beim allerersten Start (Container existiert noch nicht) einmalig auf dem Host ausführen:

```bash
docker compose --profile optional up -d <service>     # neo4j, crawl4ai, hermes-*
docker compose --profile monitoring up -d <service>   # prometheus, node-exporter, ...
```

Danach lässt sich der Service über Dashboard/API starten und stoppen.

---

## Hinweise für Stack-Neustart

Nach `start_services.py --profile none` sind alle optionalen Services gestoppt (Container existieren aber noch). Beim nächsten Start via Dashboard/API → Container.start() (kein compose-Overhead, schnell).

Nach `docker compose down` oder `docker rm` der Container → vor dem nächsten Dashboard-Start wieder einmalig `docker compose --profile … up -d <service>` auf dem Host.
