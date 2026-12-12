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
  n8n-runners auf `:2`, siehe unten), `docs/planning/image-pinning-baseline.yml`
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

### n8n (automatisch, Tag `:2`)

`n8nio/n8n` und `n8nio/runners` nutzen den gleitenden Tag `:2` (neueste 2.x,
nie v3). Der LaunchAgent `de.lupus.n8n-auto-update` startet täglich um 04:15
`scripts/n8n-auto-update.sh` (verpasste Läufe holt macOS nach dem Aufwachen
nach). Log: `~/Library/Logs/n8n-auto-update.log`, Ergebnis zusätzlich als
macOS-Mitteilung.

Ablauf des Skripts (Abbruch vor jeder Änderung, wenn eine Prüfung fehlschlägt):

1. Compose-Dateien und Projekt aus dem Label des laufenden n8n-Containers
   übernehmen (gleiche Overrides wie `start_services.py`); der ausgecheckte
   Stand muss `:2` verwenden.
2. `n8nio/n8n:2` und `n8nio/runners:2` ziehen. Weichen ihre Versionen
   voneinander ab (Release noch nicht vollständig), passiert nichts bis zum
   nächsten Lauf.
3. `n8n/task-runners.json` gegen `/etc/n8n-task-runners.json` des neuen Images
   abgleichen. Bei Abweichung wird die Image-Datei mit unserer
   `NODE_FUNCTION_ALLOW_BUILTIN`-Allowlist übernommen; die Änderung im Repo
   anschließend committen.
4. `pg_dump` nach `backups/pre-n8n-update_<alt>_to_<neu>_<ts>.dump`
   (die letzten 5 bleiben).
5. Nur `n8n` und `n8n-runners` neu erstellen (`--no-deps`), dann Healthcheck
   (`/healthz` und registrierter JS-Runner).

Manuell auslösen: `./scripts/n8n-auto-update.sh` oder
`launchctl kickstart gui/$(id -u)/de.lupus.n8n-auto-update`.
Pausieren: `launchctl bootout gui/$(id -u)/de.lupus.n8n-auto-update`.

**Rollback:** Migrationen macht ein älteres Image nicht rückgängig. Entweder
`n8n db:revert` im laufenden Container (vor dem Image-Wechsel) oder Restore des
Dumps, dann n8n und runners in `docker-compose.yml` vorübergehend auf die alte
exakte Version setzen und den LaunchAgent pausieren.

**`.env` sichern:** Ohne `N8N_ENCRYPTION_KEY` sind Credentials nach einem
Restore unbrauchbar (siehe [08_backup_and_recovery.md](../08_backup_and_recovery.md)).

**Major-Version 3.0** bleibt manuell (Breaking Changes, siehe
[v3.0-Breaking-Changes](https://docs.n8n.io/changelog/v30-breaking-changes)).
Vor dem Sprung die Workflows in `n8n-tool-workflows/` gegen die Liste prüfen.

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
