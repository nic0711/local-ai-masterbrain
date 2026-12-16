#!/usr/bin/env bash
# Aktualisiert n8n und n8n-runners automatisch auf die neueste stabile Version der
# Linie N8N_UPDATE_MAJOR (Standard 3).
# Laeuft per LaunchAgent (de.lupus.n8n-auto-update) oder manuell.
#
# Sicherheitskontrollen (jede bricht ab, bevor am Stack etwas geaendert wird):
#   1. Karenzzeit: nur Versionen, deren Tags fuer n8n UND runners seit
#      MIN_AGE_DAYS auf Docker Hub liegen (kompromittierte Releases werden
#      meist vorher entdeckt und zurueckgezogen). Nur Stable-Kanal: nichts,
#      was neuer ist als der Tag `stable` (3.7.x = `next`/`beta` bleibt aussen vor).
#      N8N_UPDATE_TARGET=<x.y.z> waehlt eine Version fest und ueberspringt die Karenzzeit.
#   2. Digest-Pinning: Version + Index-Digest aus Docker Hub landen in .env
#      (N8N_IMAGE, N8N_RUNNERS_IMAGE), Pull und Start nur per Digest
#   3. CVE-Gate: Trivy; neue CRITICAL-Funde gegenueber dem laufenden Image -> Abbruch
#   4. task-runners.json selbstheilend mit unserer Allowlist
#   5. pg_dump vor den Migrationen, Healthcheck danach
set -euo pipefail

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO_DIR/.env"
RUNNER_CONFIG="$REPO_DIR/n8n/task-runners.json"
LOCK_DIR="${TMPDIR:-/tmp}/n8n-auto-update.lock"
MIN_AGE_DAYS="${N8N_UPDATE_MIN_AGE_DAYS:-3}"
MAJOR="${N8N_UPDATE_MAJOR:-3}"   # Major-Spruenge (z. B. 4.0) bewusst manuell: Wert erst nach Pruefung anheben
TARGET="${N8N_UPDATE_TARGET:-}"
KEEP_DUMPS=5
TRIVY_IMAGE="aquasec/trivy@sha256:7cced7cae583819fc7806d4cbc0dbbc7cad18b99f7d3e235192e6da8c091045c"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
notify() {
  log "$1"
  osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "n8n-Auto-Update"' \
            -e 'end run' "$1" >/dev/null 2>&1 || true
}
image_version() { docker image inspect "$1" --format '{{index .Config.Labels "org.opencontainers.image.version"}}'; }

mkdir "$LOCK_DIR" 2>/dev/null || { log "Laeuft bereits, Abbruch."; exit 0; }
tmp="$(mktemp -d)"
trap 'rmdir "$LOCK_DIR"; rm -rf "$tmp"' EXIT

docker info >/dev/null 2>&1 || { log "Docker laeuft nicht, nichts zu tun."; exit 0; }
docker inspect n8n >/dev/null 2>&1 || { log "Container n8n existiert nicht, nichts zu tun."; exit 0; }
[[ "$MIN_AGE_DAYS" =~ ^[0-9]+$ ]] || { log "N8N_UPDATE_MIN_AGE_DAYS ungueltig."; exit 1; }
[[ "$MAJOR" =~ ^[0-9]+$ ]] || { log "N8N_UPDATE_MAJOR ungueltig."; exit 1; }
[[ -z "$TARGET" || "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { log "N8N_UPDATE_TARGET ungueltig."; exit 1; }

# Compose-Dateien und Projekt exakt wie beim letzten Start (start_services.py)
compose_files="$(docker inspect n8n --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}')"
project="$(docker inspect n8n --format '{{index .Config.Labels "com.docker.compose.project"}}')"
compose_args=(-p "$project")
IFS=',' read -r -a files <<< "$compose_files"
for f in "${files[@]}"; do compose_args+=(-f "$f"); done

# Ausgecheckter Stand muss die Images aus .env beziehen, sonst wirkt das Update nicht
grep -q 'image: ${N8N_IMAGE:' "$REPO_DIR/docker-compose.yml" \
  && grep -q 'image: ${N8N_RUNNERS_IMAGE:' "$REPO_DIR/docker-compose.yml" \
  || { log "docker-compose.yml nutzt nicht N8N_IMAGE/N8N_RUNNERS_IMAGE, Abbruch."; exit 0; }

current="$(image_version "$(docker inspect n8n --format '{{.Image}}')")"
current_runners="$(image_version "$(docker inspect n8n-runners --format '{{.Image}}')")"
semver='^[0-9]+\.[0-9]+\.[0-9]+$'
for v in "$current" "$current_runners"; do
  [[ "$v" =~ $semver ]] || { log "Ungueltiges Versionslabel '$v' im laufenden Container, Abbruch."; exit 1; }
done

# Neueste stabile Version der Linie $MAJOR, die fuer beide Repos lange genug veroeffentlicht ist.
# Docker Hub ist nachts nach dem Aufwachen oft noch nicht erreichbar: bis ~6 Minuten wiederholen.
candidate="$(python3 - "$MIN_AGE_DAYS" "$MAJOR" "$TARGET" <<'PY'
import json, re, sys, time, urllib.request
from datetime import datetime, timedelta, timezone
min_age, major, target = int(sys.argv[1]), sys.argv[2], sys.argv[3]
cutoff = datetime.now(timezone.utc) - timedelta(days=min_age)
vkey = lambda v: tuple(map(int, v.split(".")))
def fetch(url):
    for attempt in range(8):
        try:
            return json.load(urllib.request.urlopen(url, timeout=30))
        except OSError:
            if attempt == 7:
                raise
            time.sleep(45)
def tags(repo):
    out, stable, url = {}, None, f"https://hub.docker.com/v2/repositories/n8nio/{repo}/tags?page_size=100&ordering=last_updated"
    for _ in range(8):
        data = fetch(url)
        for t in data["results"]:
            name, pushed, digest = t["name"], t.get("tag_last_pushed"), t.get("digest") or ""
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
                continue
            if re.fullmatch(rf"{major}\.\d+\.\d+", name) and pushed:
                out[name] = (digest, datetime.fromisoformat(pushed.replace("Z", "+00:00")))
        stable_digest = next((t["digest"] for t in data["results"] if t["name"] == "stable"), None)
        if stable_digest:
            stable = max((n for n, (d, _) in out.items() if d == stable_digest), key=vkey, default=stable)
        url = data.get("next")
        # genug Seiten, sobald der Stable-Tag bekannt ist und eine Version die Karenzzeit erfuellt
        if not url or (stable and any(t <= cutoff for _, t in out.values())):
            break
    return out, stable
n8n, st_n8n = tags("n8n")
runners, st_runners = tags("runners")
if target:
    ok = {target} if target in n8n and target in runners else set()
else:
    # nur Stable-Kanal und nicht juenger als die Karenzzeit
    limit = min(filter(None, [st_n8n, st_runners]), key=vkey, default=None)
    ok = {v for v in set(n8n) & set(runners)
          if limit and vkey(v) <= vkey(limit) and n8n[v][1] <= cutoff and runners[v][1] <= cutoff}
if ok:
    v = max(ok, key=vkey)
    print(v, n8n[v][0], runners[v][0])
PY
)" || { log "Docker-Hub-Abfrage fehlgeschlagen, naechster Lauf."; exit 0; }
[[ -n "$candidate" ]] || { log "Keine stabile $MAJOR.x-Version${TARGET:+ ($TARGET)} aelter als $MIN_AGE_DAYS Tage fuer beide Images gefunden."; exit 0; }
read -r new n8n_digest runners_digest <<< "$candidate"

newest="$(printf '%s\n%s\n' "$current" "$new" | sort -V | tail -1)"
if [[ "$current" == "$current_runners" && ( "$new" == "$current" || "$newest" == "$current" ) ]]; then
  log "Aktuell: n8n $current (Kandidat mit >= $MIN_AGE_DAYS Tagen: $new)."
  exit 0
fi
new_image="n8nio/n8n:$new@$n8n_digest"
new_runners_image="n8nio/runners:$new@$runners_digest"
log "Update verfuegbar: $current -> $new"

docker pull -q "$new_image" >/dev/null
docker pull -q "$new_runners_image" >/dev/null
[[ "$(image_version "$new_image")" == "$new" && "$(image_version "$new_runners_image")" == "$new" ]] \
  || { notify "Update $new abgebrochen: Versionslabel passt nicht zum Tag."; exit 1; }

# CVE-Gate: CRITICAL-Funde, die das laufende Image nicht hat
critical_ids() {
  docker run --rm --cap-drop=ALL --security-opt no-new-privileges:true \
    -v /var/run/docker.sock:/var/run/docker.sock:ro -v trivy-cache:/root/.cache \
    "$TRIVY_IMAGE" image --quiet --format json --severity CRITICAL "$1" \
  | python3 -c 'import json,sys
r=json.load(sys.stdin)
print("\n".join(sorted({v["VulnerabilityID"] for x in r.get("Results") or [] for v in x.get("Vulnerabilities") or []})))'
}
new_cves=""
for pair in "$(docker inspect n8n --format '{{.Image}}') $new_image" \
            "$(docker inspect n8n-runners --format '{{.Image}}') $new_runners_image"; do
  read -r old_img new_img <<< "$pair"
  critical_ids "$old_img" > "$tmp/old.txt" || { notify "Update $new abgebrochen: Trivy-Scan fehlgeschlagen."; exit 1; }
  critical_ids "$new_img" > "$tmp/new.txt" || { notify "Update $new abgebrochen: Trivy-Scan fehlgeschlagen."; exit 1; }
  new_cves+="$(comm -13 "$tmp/old.txt" "$tmp/new.txt")"
done
if [[ -n "${new_cves//[[:space:]]/}" ]]; then
  notify "Update $new abgebrochen: neue CRITICAL-CVEs ($(tr '\n' ' ' <<< "$new_cves"))."
  exit 1
fi
log "CVE-Gate ok: keine neuen CRITICAL-Funde."

# Runner-Konfiguration des neuen Images mit unserer Kopie vergleichen.
# Unsere Kopie unterscheidet sich gewollt nur in NODE_FUNCTION_ALLOW_BUILTIN.
upstream_config="$(docker run --rm --entrypoint cat "$new_runners_image" /etc/n8n-task-runners.json)"
config_diff="$(diff <(grep -v NODE_FUNCTION_ALLOW_BUILTIN <<< "$upstream_config") \
                    <(grep -v NODE_FUNCTION_ALLOW_BUILTIN "$RUNNER_CONFIG") || true)"

# Selbstheilend: weicht die Image-Konfig ab, wird sie mit unserer Allowlist
# uebernommen (Datei im Repo aendert sich, git status zeigt es). Abbruch nur,
# wenn die Allowlist nicht sicher uebertragen werden kann.
runner_config_ok() {
  [[ -z "$config_diff" ]] && return 0
  local allow merged
  allow="$(sed -n 's/.*"NODE_FUNCTION_ALLOW_BUILTIN": *"\([^"]*\)".*/\1/p' "$RUNNER_CONFIG")"
  [[ "$allow" =~ ^[a-z0-9_,]+$ ]] || { log "Allowlist in $RUNNER_CONFIG nicht gefunden oder ungueltig."; return 1; }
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
  notify "Update $current -> $new abgebrochen: task-runners.json konnte nicht angepasst werden."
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

# .env atomar anpassen (Rechte bleiben, andere Zeilen unberuehrt)
cp -p "$ENV_FILE" "$tmp/env"
grep -v -E '^(N8N_IMAGE|N8N_RUNNERS_IMAGE)=' "$ENV_FILE" > "$tmp/env" || true
printf 'N8N_IMAGE=%s\nN8N_RUNNERS_IMAGE=%s\n' "$new_image" "$new_runners_image" >> "$tmp/env"
mv "$tmp/env" "$ENV_FILE"
log ".env: N8N_IMAGE=$new_image"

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
