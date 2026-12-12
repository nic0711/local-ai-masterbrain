# 21. Hermes Agent

Autonomer KI-Agent von [NousResearch](https://github.com/NousResearch/hermes-agent) (MIT-Lizenz), integriert als optionaler Stack-Service.

## Architektur

```
Teams / Web-Chat
      │
      ▼
hermes-gateway (Container)   ←→   Ollama (host.docker.internal:11434)
      │ shared volume
      ▼
hermes-dashboard (Container)
      │
      ▼
agent.brain.local (Caddy → forward_auth)
```

Zwei Services teilen sich ein Docker-Volume (`hermes_data`):

| Container | Funktion | Port |
|---|---|---|
| `hermes-gateway` | KI-Agent-Prozess + Teams-Gateway | intern |
| `hermes-dashboard` | Web-UI | 9119 (intern) |

## Starten

### Über das Dashboard (empfohlen)

Admin-Tab → Macro **„Hermes Agent starten"**

Das Macro startet `hermes-gateway` und `hermes-dashboard`. Beim ersten Start wird das Docker-Image automatisch gebaut (~5 Minuten, einmalig).

### Manuell

```bash
# Image einmalig bauen
docker compose build hermes-gateway

# Services starten
docker compose --profile optional up -d hermes-gateway hermes-dashboard

# Stoppen
docker compose stop hermes-dashboard hermes-gateway
```

### Autostart

`AUTOSTART_HERMES=true` (Standard in `.env.example`) startet `hermes-gateway` und `hermes-dashboard` automatisch mit dem Stack (`start_services.py`). Auf `false` setzen, um Hermes weiterhin manuell/über das Dashboard-Macro zu starten.

## Konfiguration

### `.env` – Pflichtfelder

```bash
HERMES_HOSTNAME=agent.brain.local
HERMES_UID=1000          # id -u
HERMES_GID=1000          # id -g

# Basic-Auth für hermes-dashboard – ohne eigenen Auth-Provider verweigert Hermes
# den Bind auf 0.0.0.0 (Sicherheitscheck). Caddy forward_auth bleibt die eigentliche
# Zugriffskontrolle, dieser Layer erfüllt nur Hermes' interne Vorbedingung.
HERMES_DASHBOARD_USER=admin
HERMES_DASHBOARD_PASSWORD=       # openssl rand -hex 16
HERMES_DASHBOARD_AUTH_SECRET=    # openssl rand -hex 32
```

Ohne gesetztes `HERMES_DASHBOARD_PASSWORD` registriert Hermes keinen Auth-Provider und der `hermes-dashboard`-Container bleibt trotz `AUTOSTART_HERMES=true` unerreichbar (`docker logs hermes-dashboard` zeigt dann „Refusing to bind dashboard to 0.0.0.0"). Login erfolgt unter `https://agent.brain.local/login` mit `HERMES_DASHBOARD_USER`/`HERMES_DASHBOARD_PASSWORD` – unabhängig vom eigentlichen Masterbrain-Login (Caddy `forward_auth`/Supabase), das man ohnehin schon passiert haben muss, um `agent.brain.local` zu erreichen.

### `/etc/hosts` (lokal)

```bash
sudo sh -c 'echo "127.0.0.1 agent.brain.local" >> /etc/hosts'
```

### Modell anpassen

Hermes liest `/opt/data/config.yaml` (Volume `hermes_data`) plus den Managed Scope `/etc/hermes` (siehe unten); eine `cli-config.yaml` unter `/opt/data` wird ignoriert.

**Zwei Ebenen:**
- `hermes-managed/` (Repo) ist read-only als `/etc/hermes` eingebunden (Hermes *Managed Scope*). `config.yaml` und `.env` dort werden blattweise **über** die Volume-Konfig gelegt, Listen komplett ersetzt; die `.env` wird zuletzt und mit Vorrang geladen. Weder Agent noch Dashboard oder `hermes config set` können diese Werte ändern. Festgeschrieben: Modell-Anbieter und Endpunkt (lokales Ollama), alle `auxiliary`-Hilfsaufgaben, Teams-Toolsets und -Admins, `TEAMS_ALLOW_ALL_USERS=false`, `GATEWAY_ALLOW_ALL_USERS=false`.
- `/opt/data/config.yaml` (Volume) bleibt für die Einrichtung beschreibbar (Dashboard, `hermes setup`, `hermes config set`). `hermes-config/config.yaml` im Repo ist der Ausgangsstand.

Änderungen an `hermes-managed/` nur im Repo, danach `docker restart hermes-gateway hermes-dashboard`. Wirksamen Stand prüfen:

```bash
docker exec -u hermes hermes-gateway sh -c 'cd /opt/hermes && python3 -c "from hermes_cli.config import load_config as l; c=l(); print(c[\"model\"], c[\"platform_toolsets\"][\"teams\"])"'
```

**Optional festschreiben:** Volume-Stand ins Repo übernehmen (`docker exec hermes-gateway cat /opt/data/config.yaml > hermes-config/config.yaml`) und in `docker-compose.yml` die auskommentierte Zeile `./hermes-config/config.yaml:/opt/data/config.yaml:ro` bei `hermes-gateway` und `hermes-dashboard` aktivieren. Für die Sicherheit nicht mehr nötig, da die kritischen Schlüssel im Managed Scope liegen.

Das Modell (`model.default`, z. B. `gemma4:12b-mlx`) bleibt einstellbar. Prüfen: `ollama show <modell>` → `capabilities` enthält `tools`.

### Hilfsaufgaben (auxiliary)

Bei `provider: auto` fällt Hermes bei Fehlern des lokalen Modells auf OpenRouter, Nous und API-Key-Anbieter zurück. Deshalb ist jede Aufgabe auf `provider: custom` mit `base_url: http://host.docker.internal:11434/v1` gesetzt (leeres `model` = `model.default`); `free_only: true` deckt nicht aufgeführte Aufgaben ab. `provider: main` oder `ollama` funktionieren im Auxiliary-Pfad nicht (verlangen einen `*_API_KEY`).

### Teams-Einschränkungen

In `hermes-managed/config.yaml`:
- `platform_toolsets.teams`: nur `memory`, `todo`, `clarify`, `session_search` – kein Terminal, keine Code-Ausführung, kein Web/Browser, kein `file` (würde beide Vaults inkl. `/vault-medizin` erreichen), keine `skills`.
- `platforms.teams.extra.allow_admin_from`: Teams-IDs (AAD Object ID) mit Zugriff auf alle Slash-Befehle (u. a. `/model`). Eine leere Liste schaltet die Sperre ab, daher steht dort ein Platzhalter, bis die eigene ID eingetragen ist. Übrige User dürfen nur `help`, `status`, `whoami`; die eigene ID zeigt `/whoami`.

Zugriff nur mit Allowlist: `TEAMS_ALLOWED_USERS` (Stack-`.env`). Ohne Eintrag lehnt Hermes alle Absender ab; die Freigabe für alle ist im Managed Scope gesperrt.

## Microsoft Teams Gateway

### Einmalige Azure-Registrierung

1. **Azure Portal → App registrations → New registration**
   - Name: `Hermes Agent` (beliebig)
   - Supported account types: *Single tenant*
   - Redirect URI: leer lassen
   - → **Application (client) ID** notieren → `TEAMS_CLIENT_ID`
   - → **Directory (tenant) ID** notieren → `TEAMS_TENANT_ID`

2. **Certificates & secrets → New client secret**
   - Beschreibung und Ablaufdatum wählen → **Value** notieren → `TEAMS_CLIENT_SECRET`

3. **Azure Bot Service erstellen** (Marketplace: „Azure Bot")
   - Bot handle: beliebig
   - Messaging endpoint: `https://<öffentliche-URL>:3978/api/messages`
   - App ID: die oben erstellte App-ID eintragen

4. **Channels → Microsoft Teams** aktivieren

5. **Eigene AAD Object-ID** ermitteln (Azure AD → Users → dein Account → Object ID)
   → in `TEAMS_ALLOWED_USERS` eintragen

### `.env` für Teams

```bash
TEAMS_CLIENT_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
TEAMS_CLIENT_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
TEAMS_TENANT_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
TEAMS_ALLOWED_USERS=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
TEAMS_PORT=3978
```

### Öffentliche Erreichbarkeit

Teams sendet Webhooks an den Bot – der Stack muss von außen erreichbar sein:

```bash
# Lokale Entwicklung: Cloudflare Tunnel (kostenlos)
cloudflared tunnel --url http://localhost:3978

# Oder: Port 3978 in Caddy / Firewall freigeben (für Server-Betrieb)
```

Den Tunnel-URL als Messaging Endpoint im Azure Bot Service eintragen.

## Web-Dashboard ohne Teams

Das Web-Dashboard auf `https://agent.brain.local` funktioniert auch ohne Teams-Konfiguration. Leere `TEAMS_*`-Variablen deaktivieren den Teams-Gateway automatisch.

## Erreichbarkeit anderer Stack-Services

`hermes-gateway` läuft im selben Docker-Compose-Default-Netzwerk wie alle anderen Stack-Services und kann sie direkt über den Container-Namen erreichen, z. B.:

```
http://n8n:5678
http://qdrant:6333
http://neo4j:7474
http://searxng:8080
```

Für eine echte Tool-Anbindung (z. B. Hermes soll Qdrant/Neo4j abfragen oder Ergebnisse über den n8n-Webhook `kb-ingest-research` in die Wissensdatenbank schreiben, siehe [`docs/27_knowledge_base.md`](27_knowledge_base.md)) reicht Netzwerk-Erreichbarkeit allein nicht aus – Hermes bräuchte dafür einen MCP-Server, der diese Endpunkte als Tools bereitstellt (`mcp_servers:` in `hermes-config/config.yaml`, siehe `hermes-agent/cli-config.yaml.example`). Ein solcher MCP-Server existiert im Stack aktuell nicht und ist bewusst nicht Teil dieser Integration – möglicher Folgeschritt.

## Image-Build und CVE-Pins (Overlay)

Das Image entsteht in zwei Stufen: `hermes-base` baut den unveränderten Upstream-Stand aus `hermes-agent/`,
`hermes-gateway` legt darüber `hermes-overlay/` und spielt Debian-Sicherheitsupdates ein. Python-Pakete mit
behebbaren CVEs stehen als Mindestversionen in `hermes-overlay/pins.txt`; `apply-pins.py` hebt nur an, wenn die
installierte Version älter ist (kein Downgrade bei Hermes-Updates, das Build-Log zeigt, welche Pins greifen).

## Updates (automatisch)

`scripts/hermes-auto-update.sh`, LaunchAgent `de.lupus.hermes-auto-update` täglich 04:45,
Log `~/Library/Logs/hermes-auto-update.log`, Ergebnis als macOS-Mitteilung. Ablauf (Abbruch vor jeder
Änderung am laufenden Stack, wenn eine Prüfung fehlschlägt):

1. Kandidat: neuestes stabiles GitHub-Release von `NousResearch/hermes-agent` (keine Canary/Pre-Releases),
   seit mindestens 3 Tagen veröffentlicht (`HERMES_UPDATE_MIN_AGE_DAYS`). Tag-Commit muss auf upstream `main` liegen.
   Major-Sprünge (z. B. v1 → v2) werden nur gemeldet.
2. Schutz-Merkmale im neuen Quellstand: Managed Scope (`/etc/hermes`), `auxiliary.free_only`,
   `TEAMS_ALLOW_ALL_USERS`. Fehlt eines, bricht das Update ab, statt Hermes ohne Härtung zu starten.
3. Build aus `git archive` des Tags (Submodul-Arbeitsbaum bleibt unberührt), Overlay darüber,
   Image-Label `de.lupus.hermes.version`.
4. CVE-Gate: Trivy, neue CRITICAL-Funde gegenüber dem laufenden Image brechen ab.
5. Ausrollen (`hermes-gateway`, `hermes-dashboard`), Vorgänger als `hermes-agent:local-prev`.
   Rauchtest: Container stabil, Managed Scope wirksam (Teams-Toolsets, Modell, auxiliary, `ALLOW_ALL=false`),
   lokale Hilfsaufgabe (wenn Ollama läuft), Dashboard. Scheitert er, automatischer Rollback.
6. Submodul-Arbeitsbaum auf den Tag, Submodul-Bump als PR `chore/hermes-<tag>` (git-Plumbing, kein
   Branch-Wechsel im Checkout). PR mergen, damit Repo und laufender Stand übereinstimmen.

Manuell auslösen: `./scripts/hermes-auto-update.sh` oder `launchctl kickstart gui/$(id -u)/de.lupus.hermes-auto-update`.
Bestimmtes Release (ohne Karenzzeit, auch Major): `HERMES_UPDATE_TARGET=v1.0.2 ./scripts/hermes-auto-update.sh`.
Pausieren: `launchctl bootout gui/$(id -u)/de.lupus.hermes-auto-update`.

**Rollback von Hand:** `docker tag hermes-agent:local-prev hermes-agent:local`, dann
`docker compose -p localai --profile optional up -d --no-deps --no-build hermes-gateway hermes-dashboard`
(mit denselben `-f`-Dateien wie beim Start). Hermes migriert `/opt/data/config.yaml` beim Start
(`_config_version`); vor großen Sprüngen das Volume sichern.
