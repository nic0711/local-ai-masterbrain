# 04 – Updates und Rollback

> Status: Phase-1-Stand — Teil der laufenden Handbuchkonsolidierung
> (siehe `docs/planning/documentation-inventory.md`). Dieses Dokument
> beschreibt das Zielmodell aus ADR-0007 und verweist auf bestehende,
> gültige Dokumentation statt sie zu duplizieren.

## Bezug

- Entscheidungsgrundlage: [`docs/adr/0007-release-and-update-strategy.md`](../adr/0007-release-and-update-strategy.md)
- Bestehende, unverändert gültige Backup-Dokumentation: [`docs/08_backup_and_recovery.md`](../08_backup_and_recovery.md)
- Release-Manifest-Schema: [`release-manifest.schema.yml`](../../release-manifest.schema.yml)

## Release-Modell (Zielzustand laut ADR-0007)

- Jede Komponente hat ihre eigene SemVer-Versionierung.
- Zusätzlich existiert ein geprüftes Gesamt-Stack-Release mit Manifest
  (`release-manifest.schema.yml`), das referenziert: Image, Tag, Digest,
  SBOM-Referenz, Scan-Report-Referenz, Signaturstatus je Custom Image.
- Monatliches Stack-Release, unabhängige Security-Hotfixes dazwischen möglich.
- Kein automatisches Produktions-Deployment nach einem Wochenbuild.
- Kein `latest`-Tag in Produktion. Seit 2026-11 erfüllt: alle Images in
  `docker-compose.yml` sind exakt gepinnt (Ausnahme seit 2026-12: n8n und
  n8n-runners mit nächtlichem Auto-Update, siehe unten), `docs/planning/image-pinning-baseline.yml`
  ist leer, CI (`scripts/ci/check-image-pinning.sh`) verhindert neue Ausnahmen.

## Rollback-Modell

- **Grundsatz:** Das aktuelle und das vorherige Stack-Release müssen jederzeit
  rollbackfähig bleiben (kein Force-Push, keine History-Umschreibung nötig).
- **Rollback eines Merges:** Revert-Commit auf `main`, keine `git reset --hard`
  auf einen bereits gepushten Branch.
- **Rollback eines Custom-Image-Deployments:** vorheriges, im Release-Manifest
  referenziertes Image-Digest erneut deployen (Digest-Pinning ist Voraussetzung,
  siehe ADR-0008 und `docs/planning/image-pinning-baseline.yml`).
- **Rollback nach Datenwiederherstellung:** siehe `docs/08_backup_and_recovery.md`
  und ADR-0006 (Lösch-Replay nach Restore, Produktivfreigabe erst nach
  erfolgreichem Smoke-Test).

## Third-Party-Image-Updates (Dependabot)

- Dependabot (`.github/dependabot.yml`, Ecosystem `docker-compose`) schlägt
  wöchentlich neue Tags für die gepinnten Images vor, höchstens zwei offene PRs.
- Jeder Bump läuft durch dieselben Pflicht-Checks wie andere PRs; der Branch
  muss vor dem Merge aktuell sein (Branch-Schutz „strict“).
- Nach dem Merge lokal: `git pull`, dann `docker compose --profile cpu up -d <service>`.

### n8n (automatisch)

`n8nio/n8n` und `n8nio/runners` werden in `.env` mit Version und Digest
geführt (`N8N_IMAGE`, `N8N_RUNNERS_IMAGE`, z. B.
`n8nio/n8n:3.6.5@sha256:…`). Der LaunchAgent `de.lupus.n8n-auto-update`
startet täglich um 04:15 `scripts/n8n-auto-update.sh` (verpasste Läufe holt
macOS nach dem Aufwachen nach; da das Netz dann oft noch fehlt, wiederholt das Skript die Abfragen bis zu 6 Minuten). Log: `~/Library/Logs/n8n-auto-update.log`,
Ergebnis zusätzlich als macOS-Mitteilung.

Ablauf (Abbruch vor jeder Änderung, wenn eine Prüfung fehlschlägt):

1. Compose-Dateien und Projekt aus dem Label des laufenden n8n-Containers
   übernehmen (gleiche Overrides wie `start_services.py`).
2. Kandidat bestimmen: neueste Version der Linie `N8N_UPDATE_MAJOR` (Standard `3`),
   deren Tags für **beide** Images seit mindestens 3 Tagen auf Docker Hub liegen
   (`N8N_UPDATE_MIN_AGE_DAYS`) und die nicht neuer ist als der Tag `stable`
   (3.7.x = `next`/`beta` bleibt außen vor). Ist sie nicht neuer als die laufende
   Version, passiert nichts. Feste Version ohne Karenzzeit:
   `N8N_UPDATE_TARGET=3.6.5 ./scripts/n8n-auto-update.sh`.
3. Beide Images per Digest ziehen, Versionslabel gegen den Tag prüfen.
4. CVE-Gate: Trivy-Scan von altem und neuem Image (nur CRITICAL); neue Funde
   brechen ab. Der erste Lauf lädt die Trivy-Datenbank und dauert einige Minuten.
5. `n8n/task-runners.json` gegen `/etc/n8n-task-runners.json` des neuen Images
   abgleichen; bei Abweichung wird die Image-Datei mit unserer
   `NODE_FUNCTION_ALLOW_BUILTIN`-Allowlist übernommen (danach im Repo committen).
6. `pg_dump` nach `backups/pre-n8n-update_<alt>_to_<neu>_<ts>.dump`
   (die letzten 5 bleiben).
7. `N8N_IMAGE`/`N8N_RUNNERS_IMAGE` in `.env` ersetzen, nur `n8n` und
   `n8n-runners` neu erstellen (`--no-deps`), Healthcheck (`/healthz` und
   registrierter JS-Runner).

Manuell auslösen: `./scripts/n8n-auto-update.sh` oder
`launchctl kickstart gui/$(id -u)/de.lupus.n8n-auto-update`.
Pausieren: `launchctl bootout gui/$(id -u)/de.lupus.n8n-auto-update`.

**Rollback:** Migrationen macht ein älteres Image nicht rückgängig. Entweder
`n8n db:revert` im laufenden Container (vor dem Image-Wechsel) oder Restore des
Dumps, dann `N8N_IMAGE`/`N8N_RUNNERS_IMAGE` in `.env` auf die alte Version
(mit Digest) zurücksetzen und den LaunchAgent pausieren.

**`.env` sichern:** Ohne `N8N_ENCRYPTION_KEY` sind Credentials nach einem
Restore unbrauchbar (siehe [08_backup_and_recovery.md](../08_backup_and_recovery.md)).

**Major-Sprünge bleiben manuell.** Das Skript folgt der Linie `N8N_UPDATE_MAJOR`
(Standard 3); für 4.0 den Wert erst nach Prüfung der
[Breaking Changes](https://docs.n8n.io/changelog/v30-breaking-changes) anheben.
Weder `:latest` noch `:stable` verwenden: Der Tag wandert unbemerkt, umgeht
Karenzzeit, CVE-Gate und Dump.

**Sprung 2.x → 3.x (2026-12-16):** Migration 2.50.9 → 3.6.5 vorher gegen eine
Kopie der Produktiv-DB und mit externen Runnern getestet (25 Migrationen, 71
Workflows, JS- und Python-Code-Node). Die 3 aktiven Workflows nutzen keine
entfernten Nodes. Inaktiv betroffen: 2× „Write Binary File“ (Crawl4AI-Workflows),
1× LangChain-Code-Node (`V1 ocal RAG AI Agent`). `WEBHOOK_URL` heißt jetzt
`N8N_WEBHOOK_URL`. Ab 3.5.0 gibt es keinen Migration Report mehr; vor einem
Major-Sprung deshalb auf der alten Version unter *Settings → Migration Report* prüfen.

### Hermes Agent (automatisch)

`scripts/hermes-auto-update.sh` (LaunchAgent `de.lupus.hermes-auto-update`, 04:45): stabile Releases nach
3 Tagen Karenzzeit, Prüfung der Schutz-Merkmale, Build aus dem Tag, Trivy-CVE-Gate, Rauchtest mit automatischem
Rollback, Submodul-Bump als PR. Details: [21_hermes_agent.md](../21_hermes_agent.md#updates-automatisch).

## Custom-Image-Deployment ohne Repo-Cutover (Verfahren, 2026-10-25 durchgeführt)

Für `auth-gateway`, `python-nlp-service`, `ocr-service` und `tts-service` (Compose-Projekt `localai`,
`build:` ohne `image:`, implizite Namen `localai-<service>:latest`). Der Produktiv-Checkout bleibt
unverändert, denn `auth-gateway` bindet ihn als `/opt/project` ein und führt dort `docker compose` aus.

1. **Vorprüfung:** alle Container und die vier Services `healthy`, mindestens 20 GB frei, Backup geprüft (siehe `docs/08_backup_and_recovery.md`).
2. **Bauen aus separatem Worktree** von `origin/main` (nicht aus dem Produktiv-Checkout), `docker build --no-cache` mit denselben Contexts wie im Compose (`auth-gateway` und `python-nlp-service`: Repo-Root mit `-f <svc>/Dockerfile` und `--build-arg GIT_COMMIT=unknown`; `ocr-service` und `tts-service`: eigener Ordner). Tag `localai-<svc>:sec-<datum>`. Versionen im Image prüfen.
3. **Rollback-Tag** auf das laufende Image: `docker tag $(docker inspect <svc> --format '{{.Image}}') "localai-<svc>:rollback-<datum>"`. In zsh `"${s}"` statt `$s:` nutzen (`:r` wird sonst als Modifier gelesen).
4. **Cutover je Service nacheinander** (nlp, ocr, tts, zuletzt auth-gateway): `docker tag localai-<svc>:sec-<datum> localai-<svc>:latest`, dann mit allen vier Compose-Dateien (`docker-compose.yml`, `…override.public.yml`, `…override.public.supabase.yml`, `…override.none.yml`) und `-p localai`: erst `up --dry-run --no-deps --no-build <svc>` (genau ein „Recreate“), dann `up -d --no-deps --no-build <svc>`.
5. **Prüfung je Service** (Health, Funktionsaufruf, Logs). `auth-gateway` ist für alle geschützten Routen kurz nicht erreichbar (ca. 7 s).
6. **Rollback ohne Konfigurationsänderung:** `docker tag localai-<svc>:rollback-<datum> localai-<svc>:latest`, dann derselbe `up -d --no-deps --no-build <svc>`. Volumes und Mounts bleiben unberührt.
7. **Aufräumen:** Worktree entfernen. Rollback-Tags und alte Images ca. 7 Tage behalten.

Hinweis: `python-nlp-service` meldet `/ready` mit 503, solange Neo4j (Profil `optional`) nicht läuft. Das ist erwartet.
