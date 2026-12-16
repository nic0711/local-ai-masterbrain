#!/usr/bin/env bash
# Aktualisiert Hermes Agent (Submodul hermes-agent/) automatisch auf das neueste
# stabile Release. Laeuft per LaunchAgent (de.lupus.hermes-auto-update) oder manuell.
#
# Sicherheitskontrollen (1-5 brechen ab, bevor am laufenden Stack etwas geaendert wird):
#   1. Karenzzeit: nur GitHub-Releases (kein Pre-Release/Canary), die seit
#      MIN_AGE_DAYS veroeffentlicht sind; Tag-Commit muss auf upstream main liegen
#   2. Nur gleiche Major-Version; Major-Spruenge melden statt einspielen
#   3. Schutz-Merkmale im neuen Quellstand vorhanden (Managed Scope /etc/hermes,
#      auxiliary.free_only, TEAMS_ALLOW_ALL_USERS, security.allow_lazy_installs)
#      - sonst liefe Hermes ohne Haertung
#   4. Build aus `git archive` des Tags (Arbeitsbaum bleibt unberuehrt), Overlay darueber
#   5. CVE-Gate: Trivy; neue CRITICAL-Funde gegenueber dem laufenden Image -> Abbruch
#   6. Rauchtest nach dem Start (Container laufen, jeder Managed-Scope-Wert wirksam, Hilfsaufgabe
#      lokal, Dashboard); scheitert er, automatischer Rollback auf das vorherige Image
#   7. Submodul-Bump als PR (git-Plumbing, ohne Branch-Wechsel im Arbeitsbaum)
set -euo pipefail

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SUB_DIR="$REPO_DIR/hermes-agent"
LOCK_DIR="${TMPDIR:-/tmp}/hermes-auto-update.lock"
MIN_AGE_DAYS="${HERMES_UPDATE_MIN_AGE_DAYS:-3}"
TARGET="${HERMES_UPDATE_TARGET:-}"  # optional fester Tag (manuell), ueberspringt Karenzzeit
UPSTREAM="NousResearch/hermes-agent"
PR_REPO="nic0711/local-ai-masterbrain"
COMMIT_EMAIL="4477547+nic0711@users.noreply.github.com"
VERSION_LABEL="de.lupus.hermes.version"
TRIVY_IMAGE="aquasec/trivy@sha256:7cced7cae583819fc7806d4cbc0dbbc7cad18b99f7d3e235192e6da8c091045c"
OLLAMA_URL="http://host.docker.internal:11434"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
notify() {
  log "$1"
  osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "Hermes-Auto-Update"' \
            -e 'end run' "$1" >/dev/null 2>&1 || true
}

retry() { local i; for i in 1 2 3 4 5 6 7 8; do "$@" && return 0; sleep 45; done; return 1; }

mkdir "$LOCK_DIR" 2>/dev/null || { log "Laeuft bereits, Abbruch."; exit 0; }
tmp="$(mktemp -d)"
trap 'rmdir "$LOCK_DIR"; rm -rf "$tmp"' EXIT

docker info >/dev/null 2>&1 || { log "Docker laeuft nicht, nichts zu tun."; exit 0; }
docker inspect hermes-gateway >/dev/null 2>&1 || { log "Container hermes-gateway existiert nicht, nichts zu tun."; exit 0; }
[[ "$MIN_AGE_DAYS" =~ ^[0-9]+$ ]] || { log "HERMES_UPDATE_MIN_AGE_DAYS ungueltig."; exit 1; }

compose_files="$(docker inspect hermes-gateway --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}')"
project="$(docker inspect hermes-gateway --format '{{index .Config.Labels "com.docker.compose.project"}}')"
compose_args=(-p "$project" --profile optional)
IFS=',' read -r -a files <<< "$compose_files"
for f in "${files[@]}"; do compose_args+=(-f "$f"); done

# Laufende Version: Label des Images, sonst Tag des im Repo committeten Submodul-Stands
running_image="$(docker inspect hermes-gateway --format '{{.Image}}')"
current="$(docker image inspect "$running_image" --format "{{index .Config.Labels \"$VERSION_LABEL\"}}" 2>/dev/null || true)"
if [[ -z "$current" || "$current" == "<no value>" ]]; then
  gitlink="$(git -C "$REPO_DIR" ls-tree HEAD hermes-agent | awk '{print $3}')"
  current="$(git -C "$SUB_DIR" describe --tags --exact-match "$gitlink" 2>/dev/null || echo unbekannt)"
fi

# Kandidat: neuestes stabiles Release (oder TARGET), Versionsvergleich inkl. altem
# Kalender-Schema (v2026.8.31 gilt als aelter als jedes v1.x)
candidate="$(python3 - "$MIN_AGE_DAYS" "$current" "$TARGET" "$UPSTREAM" <<'PY'
import json, re, sys, urllib.request
from datetime import datetime, timedelta, timezone
min_age, current, target, repo = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
def key(tag):
    m = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", tag)
    if not m:
        return None
    nums = tuple(map(int, m.groups()))
    return (0 if nums[0] >= 2000 else 1,) + nums
cutoff = datetime.now(timezone.utc) - timedelta(days=min_age)
req = urllib.request.Request(f"https://api.github.com/repos/{repo}/releases?per_page=50",
                             headers={"Accept": "application/vnd.github+json"})
# nachts nach dem Aufwachen oft noch kein DNS: bis ~6 Minuten wiederholen
for attempt in range(8):
    try:
        releases = json.load(urllib.request.urlopen(req, timeout=30))
        break
    except OSError:
        if attempt == 7:
            raise
        time.sleep(45)
ok = []
for r in releases:
    tag = r["tag_name"]
    if r["draft"] or r["prerelease"] or key(tag) is None:
        continue
    if target:
        if tag == target:
            ok.append(tag)
    elif datetime.fromisoformat(r["published_at"].replace("Z", "+00:00")) <= cutoff:
        ok.append(tag)
if not ok:
    sys.exit(0)
best = max(ok, key=key)
cur = key(current)
if cur is not None and key(best) <= cur:
    print(best, "aktuell")
    sys.exit(0)
# Major-Sprung nur bei semver->semver; vom Kalender-Schema aus zaehlt v1 als gleiche Linie
jump = cur is not None and cur[0] == 1 and key(best)[1] != cur[1]
print(best, "major" if jump and not target else "ok")
PY
)" || { log "GitHub-Abfrage fehlgeschlagen, naechster Lauf."; exit 0; }
read -r new major_jump <<< "$candidate" || true

[[ -n "${new:-}" ]] || { log "Kein stabiles Release aelter als $MIN_AGE_DAYS Tage gefunden${TARGET:+ (Ziel $TARGET)}."; exit 0; }
if [[ "$major_jump" == "aktuell" ]]; then
  log "Aktuell: Hermes $current (Kandidat mit >= $MIN_AGE_DAYS Tagen: $new)."
  exit 0
fi
if [[ "$major_jump" == "major" ]]; then
  notify "Hermes $new verfuegbar (Major-Sprung von $current): bitte manuell mit HERMES_UPDATE_TARGET=$new pruefen."
  exit 0
fi
log "Update verfuegbar: $current -> $new"

# 1. Tag holen, muss auf upstream main liegen
retry git -C "$SUB_DIR" fetch -q --tags origin
retry git -C "$SUB_DIR" fetch -q origin main
commit="$(git -C "$SUB_DIR" rev-parse "$new^{commit}")"
git -C "$SUB_DIR" merge-base --is-ancestor "$commit" origin/main \
  || { notify "Update $new abgebrochen: Tag-Commit liegt nicht auf upstream main."; exit 1; }

# 3. Schutz-Merkmale im neuen Quellstand
check_src() { local src; src="$(git -C "$SUB_DIR" show "$commit:$1" 2>/dev/null)" && grep -qF -- "$2" <<< "$src"; }
check_src hermes_cli/managed_scope.py '/etc/hermes' \
  && check_src hermes_cli/managed_scope.py 'def apply_managed_overlay' \
  && check_src agent/auxiliary_client.py '"free_only"' \
  && check_src plugins/platforms/teams/adapter.py 'TEAMS_ALLOW_ALL_USERS' \
  && check_src hermes_cli/config_defaults.py '"allow_lazy_installs"' \
  || { notify "Update $new abgebrochen: Schutz-Merkmal (Managed Scope/auxiliary/Teams) fehlt im neuen Stand."; exit 1; }

# 4. Build aus dem Tag, Overlay darueber
log "Baue hermes-agent:base-$new ..."
git -C "$SUB_DIR" archive --format=tar "$commit" > "$tmp/src.tar"
docker build -q -t "hermes-agent:base-$new" - < "$tmp/src.tar" >/dev/null \
  || { notify "Update $new abgebrochen: Build des Basis-Images fehlgeschlagen."; exit 1; }
docker build -q --label "$VERSION_LABEL=$new" \
  --build-context "base=docker-image://hermes-agent:base-$new" \
  -t "hermes-agent:candidate-$new" "$REPO_DIR/hermes-overlay" >/dev/null \
  || { notify "Update $new abgebrochen: Build des Overlays fehlgeschlagen."; exit 1; }

# 5. CVE-Gate
critical_ids() {
  docker run --rm --cap-drop=ALL --security-opt no-new-privileges:true \
    -v /var/run/docker.sock:/var/run/docker.sock:ro -v trivy-cache:/root/.cache \
    "$TRIVY_IMAGE" image --quiet --format json --severity CRITICAL "$1" \
  | python3 -c 'import json,sys
r=json.load(sys.stdin)
print("\n".join(sorted({v["VulnerabilityID"] for x in r.get("Results") or [] for v in x.get("Vulnerabilities") or []})))'
}
critical_ids "$running_image" > "$tmp/old.txt" || { notify "Update $new abgebrochen: Trivy-Scan fehlgeschlagen."; exit 1; }
critical_ids "hermes-agent:candidate-$new" > "$tmp/new.txt" || { notify "Update $new abgebrochen: Trivy-Scan fehlgeschlagen."; exit 1; }
new_cves="$(comm -13 "$tmp/old.txt" "$tmp/new.txt")"
if [[ -n "${new_cves//[[:space:]]/}" ]]; then
  notify "Update $new abgebrochen: neue CRITICAL-CVEs ($(tr '\n' ' ' <<< "$new_cves"))."
  exit 1
fi
log "CVE-Gate ok: CRITICAL $(wc -l < "$tmp/old.txt" | tr -d ' ') -> $(wc -l < "$tmp/new.txt" | tr -d ' '), keine neuen."

# 6. Ausrollen mit Rollback-Punkt
docker tag "$running_image" hermes-agent:local-prev
docker tag "hermes-agent:candidate-$new" hermes-agent:local
docker tag "hermes-agent:base-$new" hermes-agent:base
started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
compose_up() { (cd "$REPO_DIR" && docker compose "${compose_args[@]}" up -d --no-deps --no-build hermes-gateway hermes-dashboard >/dev/null 2>&1); }
compose_up

smoke_test() {
  local c
  for c in hermes-gateway hermes-dashboard; do
    [[ "$(docker inspect "$c" --format '{{.State.Running}} {{.RestartCount}}')" == "true 0" ]] || { log "Rauchtest: $c laeuft nicht stabil."; return 1; }
  done
  docker exec -u hermes hermes-gateway sh -c 'cd /opt/hermes && python3 - <<EOF
import os, sys
from hermes_cli.env_loader import load_hermes_dotenv
load_hermes_dotenv()
from hermes_cli.config import load_config
from hermes_cli import managed_scope
m, c = managed_scope.load_managed_config(), load_config()
assert m, "Managed Scope leer"
def leaves(d, path=()):
    for k, v in d.items():
        if isinstance(v, dict) and v:
            yield from leaves(v, path + (k,))
        else:
            yield path + (k,), v
for path, want in leaves(m):
    got = c
    for k in path:
        got = got.get(k) if isinstance(got, dict) else None
    assert got == want, ".".join(map(str, path))
for k, want in managed_scope.load_managed_env().items():
    assert os.environ.get(k) == want, k
EOF' >/dev/null 2>"$tmp/smoke.err" || { log "Rauchtest: Managed Scope nicht wirksam: $(tail -1 "$tmp/smoke.err")"; return 1; }
  if docker exec hermes-gateway sh -c "curl -sf -m 5 $OLLAMA_URL/api/tags >/dev/null"; then
    docker exec -u hermes hermes-gateway sh -c 'cd /opt/hermes && timeout 240 python3 -c "
from agent.auxiliary_client import call_llm
r = call_llm(task=\"title_generation\", messages=[{\"role\": \"user\", \"content\": \"Antworte nur mit: ok\"}], max_tokens=20)
assert r.choices[0].message.content"' >/dev/null 2>&1 || { log "Rauchtest: lokale Hilfsaufgabe scheitert."; return 1; }
  else
    log "Rauchtest: Ollama nicht erreichbar, Hilfsaufgabe uebersprungen."
  fi
  local code
  code="$(docker exec hermes-dashboard sh -c 'curl -s -o /dev/null -w "%{http_code}" -m 5 http://localhost:9119/' 2>/dev/null || true)"
  [[ "$code" =~ ^(200|30[0-9]|401)$ ]] || { log "Rauchtest: Dashboard antwortet nicht (HTTP $code)."; return 1; }
}

sleep 30
ok=0
for _ in 1 2 3; do
  if smoke_test; then ok=1; break; fi
  sleep 20
done
if [[ "$ok" != 1 ]]; then
  docker tag hermes-agent:local-prev hermes-agent:local
  compose_up
  notify "Hermes $new fehlgeschlagen (Rauchtest), Rollback auf $current. Log: ~/Library/Logs/hermes-auto-update.log"
  docker logs --since "$started" hermes-gateway 2>&1 | tail -20
  exit 1
fi

docker rmi -f "hermes-agent:candidate-$new" >/dev/null 2>&1 || true

# 7. Arbeitsbaum nachziehen und Submodul-Bump als PR
git -C "$SUB_DIR" -c advice.detachedHead=false checkout -q --force "$commit" \
  || log "Submodul-Arbeitsbaum konnte nicht auf $new gestellt werden (Build ist trotzdem $new)."
branch="chore/hermes-$new"
pr_msg="chore(hermes): Submodul auf $new (Auto-Update)"
if git -C "$REPO_DIR" fetch -q origin main \
   && ! git -C "$REPO_DIR" ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
  export GIT_INDEX_FILE="$tmp/index"
  git -C "$REPO_DIR" read-tree origin/main
  git -C "$REPO_DIR" update-index --cacheinfo "160000,$commit,hermes-agent"
  tree="$(git -C "$REPO_DIR" write-tree)"
  unset GIT_INDEX_FILE
  pr_commit="$(GIT_AUTHOR_EMAIL="$COMMIT_EMAIL" GIT_COMMITTER_EMAIL="$COMMIT_EMAIL" \
    git -C "$REPO_DIR" commit-tree "$tree" -p origin/main -m "$pr_msg")"
  if git -C "$REPO_DIR" push -q origin "$pr_commit:refs/heads/$branch" >/dev/null 2>&1 \
     && gh pr create --repo "$PR_REPO" --base main --head "$branch" --title "$pr_msg" \
          --body "Automatisch von scripts/hermes-auto-update.sh: $current -> $new, ausgerollt und Rauchtest bestanden (Managed Scope, lokale Hilfsaufgabe, Dashboard). CVE-Gate: keine neuen CRITICAL-Funde." >/dev/null 2>&1; then
    notify "Hermes aktualisiert: $current -> $new. PR fuer den Submodul-Bump ist offen."
  else
    notify "Hermes aktualisiert: $current -> $new. PR konnte nicht erstellt werden, Submodul bitte committen."
  fi
else
  notify "Hermes aktualisiert: $current -> $new (PR-Branch existiert bereits oder git fetch scheiterte)."
fi
