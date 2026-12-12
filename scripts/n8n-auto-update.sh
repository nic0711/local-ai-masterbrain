#!/usr/bin/env bash
# Aktualisiert n8n und n8n-runners auf die neueste 2.x-Version (Tag :2).
# Laeuft per LaunchAgent (de.lupus.n8n-auto-update) oder manuell.
#
# Ablauf: neue Images ziehen -> gleiche Version n8n/runners? -> task-runners.json
# noch kompatibel? -> pg_dump -> nur n8n + n8n-runners neu erstellen -> Healthcheck.
# Jede Pruefung, die fehlschlaegt, bricht ab, bevor etwas am Stack geaendert wird.
set -euo pipefail

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RUNNER_CONFIG="$REPO_DIR/n8n/task-runners.json"
LOCK_DIR="${TMPDIR:-/tmp}/n8n-auto-update.lock"
KEEP_DUMPS=5

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
notify() {
  log "$1"
  osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "n8n-Auto-Update"' \
            -e 'end run' "$1" >/dev/null 2>&1 || true
}
image_version() { docker image inspect "$1" --format '{{index .Config.Labels "org.opencontainers.image.version"}}'; }

mkdir "$LOCK_DIR" 2>/dev/null || { log "Laeuft bereits, Abbruch."; exit 0; }
trap 'rmdir "$LOCK_DIR"' EXIT

docker info >/dev/null 2>&1 || { log "Docker laeuft nicht, nichts zu tun."; exit 0; }
docker inspect n8n >/dev/null 2>&1 || { log "Container n8n existiert nicht, nichts zu tun."; exit 0; }

# Compose-Dateien und Projekt exakt wie beim letzten Start (start_services.py)
compose_files="$(docker inspect n8n --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}')"
project="$(docker inspect n8n --format '{{index .Config.Labels "com.docker.compose.project"}}')"
compose_args=(-p "$project")
IFS=',' read -r -a files <<< "$compose_files"
for f in "${files[@]}"; do compose_args+=(-f "$f"); done

# Ausgecheckter Stand muss :2 verwenden, sonst startet up -d eine feste Version
images="$(cd "$REPO_DIR" && docker compose "${compose_args[@]}" config --images 2>/dev/null)"
grep -qx 'n8nio/n8n:2' <<< "$images" && grep -qx 'n8nio/runners:2' <<< "$images" \
  || { log "docker-compose.yml im Arbeitsverzeichnis nutzt nicht n8nio/n8n:2 und n8nio/runners:2, Abbruch."; exit 0; }

current="$(image_version "$(docker inspect n8n --format '{{.Image}}')")"
current_runners="$(image_version "$(docker inspect n8n-runners --format '{{.Image}}')")"

docker pull -q n8nio/n8n:2 >/dev/null
docker pull -q n8nio/runners:2 >/dev/null
new="$(image_version n8nio/n8n:2)"
new_runners="$(image_version n8nio/runners:2)"

# Labels stammen aus fremden Images und landen in Dateinamen/Befehlen: streng pruefen
semver='^[0-9]+\.[0-9]+\.[0-9]+$'
for v in "$current" "$current_runners"; do
  [[ "$v" =~ $semver ]] || { log "Ungueltiges Versionslabel '$v', Abbruch."; exit 1; }
done
for v in "$new" "$new_runners"; do
  [[ "$v" =~ ^2\.[0-9]+\.[0-9]+$ ]] || { log "Ungueltiges oder kein 2.x-Versionslabel '$v', Abbruch."; exit 1; }
done

if [[ "$new" == "$current" && "$new_runners" == "$current_runners" ]]; then
  log "Aktuell: n8n $current, runners $current_runners."
  exit 0
fi
if [[ "$new" != "$new_runners" ]]; then
  log "n8n $new und runners $new_runners unterschiedlich (Release noch nicht vollstaendig?), naechster Lauf."
  exit 0
fi
log "Update verfuegbar: $current -> $new"

# Runner-Konfiguration des neuen Images mit unserer Kopie vergleichen.
# Unsere Kopie unterscheidet sich gewollt nur in NODE_FUNCTION_ALLOW_BUILTIN.
upstream_config="$(docker run --rm --entrypoint cat n8nio/runners:2 /etc/n8n-task-runners.json)"
config_diff="$(diff <(grep -v NODE_FUNCTION_ALLOW_BUILTIN <<< "$upstream_config") \
                    <(grep -v NODE_FUNCTION_ALLOW_BUILTIN "$RUNNER_CONFIG") || true)"

# Selbstheilend: weicht die Image-Konfig ab, wird sie mit unserer Allowlist
# uebernommen (Datei im Repo aendert sich, git status zeigt es). Abbruch nur,
# wenn die Allowlist nicht sicher uebertragen werden kann.
runner_config_ok() {
  [[ -z "$config_diff" ]] && return 0
  local allow merged
  allow="$(sed -n 's/.*"NODE_FUNCTION_ALLOW_BUILTIN": *"\([^"]*\)".*/\1/p' "$RUNNER_CONFIG")"
  [[ -n "$allow" ]] || { log "Allowlist in $RUNNER_CONFIG nicht gefunden."; return 1; }
  merged="$(sed "s/\(\"NODE_FUNCTION_ALLOW_BUILTIN\": *\"\)[^\"]*\"/\1${allow}\"/" <<< "$upstream_config")"
  grep -q "\"NODE_FUNCTION_ALLOW_BUILTIN\": *\"${allow}\"" <<< "$merged" \
    || { log "Neues Image hat kein NODE_FUNCTION_ALLOW_BUILTIN mehr."; return 1; }
  python3 -m json.tool <<< "$merged" >/dev/null || { log "Uebernommene Konfig ist kein gueltiges JSON."; return 1; }
  # In-place schreiben (gleiche Inode), da die Datei als Bind-Mount eingebunden ist
  printf '%s\n' "$merged" > "$RUNNER_CONFIG"
  log "task-runners.json aus Image $new uebernommen (Allowlist: $allow). Abweichung:"$'\n'"$config_diff"
  notify "task-runners.json an n8n $new angepasst, bitte im Repo committen."
}

if ! runner_config_ok; then
  notify "Update $current -> $new abgebrochen: task-runners.json weicht vom neuen Image ab, bitte abgleichen."
  log "Abweichung:"$'\n'"$config_diff"
  exit 1
fi

# Sicherung vor den Migrationen (Downgrade macht sie nicht rueckgaengig)
ts="$(date '+%Y%m%d_%H%M%S')"
dump="pre-n8n-update_${current}_to_${new}_${ts}.dump"
docker exec backup-cron sh -c 'umask 077; pg_dump -Fc -f "/opt/backups/$1"' _ "$dump"
[[ -s "$REPO_DIR/backups/$dump" ]] || { notify "Update abgebrochen: DB-Dump $dump fehlt oder ist leer."; exit 1; }
log "DB-Dump: backups/$dump"
(cd "$REPO_DIR/backups" && ls -t pre-n8n-update_*.dump | tail -n +$((KEEP_DUMPS + 1)) | xargs -r rm -f)

started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
(cd "$REPO_DIR" && docker compose "${compose_args[@]}" up -d --no-deps n8n n8n-runners)

for _ in $(seq 1 36); do
  if docker exec n8n wget -qO- http://localhost:5678/healthz >/dev/null 2>&1 \
     && docker logs n8n --since "$started" 2>&1 | grep -q 'Registered runner "launcher-javascript"'; then
    notify "n8n aktualisiert: $current -> $new, Runner verbunden."
    exit 0
  fi
  sleep 5
done
notify "n8n $new laeuft nicht sauber (Healthcheck/Runner). Rollback: backups/$dump, siehe docs/handbook/04-updates-und-rollback.md"
exit 1
