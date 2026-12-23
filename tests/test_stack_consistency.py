"""
Konsistenztests fuer Stack-Definition, Service-Steuerung und n8n-Workflows
(Stack-Review 2026-12, siehe docs/planning/stack-review-2026-12.md).

Laufen ohne Docker, ohne Netzwerk und ohne Supabase-Submodule: es werden nur
die versionierten Dateien gelesen. Gepruefte Invarianten:

1. On-Demand-Services (ocr-service, tts-service, neo4j, crawl4ai) liegen hinter
   dem Compose-Profil `optional`; der Kern-Stack nicht.
2. auth-gateway (`_CONTROLLABLE`/`_PROFILE_SERVICES`), Dashboard-Katalog
   (`services.js`) und docker-compose.yml sind zueinander konsistent.
3. n8n-Workflows: gueltiges JSON, Verbindungen verweisen auf Node-*Namen*
   (so importiert n8n sie), HTTP-Aufrufe adressieren Stack-Services ueber
   Servicenamen und deren echten Port - nicht ueber localhost/host.docker.internal.
4. Deaktivierte Workflows liegen nicht mehr im Standard-Importverzeichnis.
"""
import ast
import glob
import json
import os
import re
from urllib.parse import urlparse

import pytest
import yaml

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW_DIR = os.path.join(REPO_ROOT, "n8n-tool-workflows")

ON_DEMAND = {"ocr-service", "tts-service", "neo4j", "crawl4ai"}
CORE = {
    "python-nlp-service", "n8n", "n8n-runners", "qdrant", "open-webui",
    "caddy", "searxng", "redis", "grafana", "uptime-kuma", "dashboard",
}
# Hosts ausserhalb der Compose-Services, die aus dem n8n-Container erreichbar sind.
HOST_SIDE_PORTS = {11434}   # Ollama auf dem Host
SELF_PORTS = {5678}          # n8n erreicht sich selbst ueber localhost


def _load_compose():
    with open(os.path.join(REPO_ROOT, "docker-compose.yml"), encoding="utf-8") as fh:
        return yaml.safe_load(fh)["services"]


def _service_ports(svc):
    ports = set()
    for entry in svc.get("expose", []) or []:
        ports.add(int(str(entry).split("/")[0]))
    return ports


def _module_dict(path, name):
    """Liest ein Modul-Level-Dict-Literal ohne das Modul zu importieren."""
    tree = ast.parse(open(os.path.join(REPO_ROOT, path), encoding="utf-8").read())
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == name for t in node.targets
        ):
            return ast.literal_eval(node.value)
    raise AssertionError(f"{name} nicht in {path} gefunden")


def _active_workflows():
    return sorted(glob.glob(os.path.join(WORKFLOW_DIR, "*.json")))


# --------------------------------------------------------------------------
# 1. Compose-Profile
# --------------------------------------------------------------------------

@pytest.mark.parametrize("name", sorted(ON_DEMAND))
def test_on_demand_services_are_profile_optional(name):
    svc = _load_compose()[name]
    assert "optional" in (svc.get("profiles") or []), f"{name} muss profiles: [optional] haben"


@pytest.mark.parametrize("name", sorted(CORE))
def test_core_services_have_no_profile(name):
    svc = _load_compose()[name]
    assert not svc.get("profiles"), f"{name} gehoert zum Kern-Stack und darf kein Profil haben"


def test_no_core_service_depends_on_on_demand_service():
    """Ein Profil-Service als depends_on-Ziel eines Kern-Services wuerde den Start brechen."""
    services = _load_compose()
    for name, svc in services.items():
        if svc.get("profiles"):
            continue
        deps = svc.get("depends_on") or []
        deps = list(deps.keys()) if isinstance(deps, dict) else deps
        for dep in deps:
            assert dep not in ON_DEMAND, f"{name} haengt von On-Demand-Service {dep} ab"


# --------------------------------------------------------------------------
# 2. Steuerung: auth-gateway <-> Compose <-> Dashboard
# --------------------------------------------------------------------------

def test_profile_services_in_gateway_match_compose():
    services = _load_compose()
    mapping = _module_dict("auth-gateway/app.py", "_PROFILE_SERVICES")
    for key, profile in mapping.items():
        assert key in services, f"{key} fehlt in docker-compose.yml"
        assert profile in (services[key].get("profiles") or []), (
            f"{key}: Gateway nennt Profil {profile}, Compose hat {services[key].get('profiles')}"
        )


def test_optional_compose_services_with_gateway_control_are_mapped():
    """Jeder steuerbare Service hinter dem Profil optional braucht einen Host-Befehl (409-Pfad)."""
    services = _load_compose()
    controllable = _module_dict("auth-gateway/app.py", "_CONTROLLABLE")
    mapping = _module_dict("auth-gateway/app.py", "_PROFILE_SERVICES")
    for key in controllable:
        profiles = (services.get(key, {}) or {}).get("profiles") or []
        if "optional" in profiles:
            assert mapping.get(key) == "optional", f"{key} fehlt in _PROFILE_SERVICES"


def test_dashboard_controllable_services_are_allowed_by_gateway():
    js = open(os.path.join(REPO_ROOT, "dashboard/services.js"), encoding="utf-8").read()
    controllable_ui = set(re.findall(r"key: '([^']+)'[^}]*controllable: true", js))
    allowed = set(_module_dict("auth-gateway/app.py", "_CONTROLLABLE"))
    assert controllable_ui, "kein steuerbarer Dienst im Dashboard-Katalog gefunden"
    assert controllable_ui <= allowed, f"Dashboard bietet Steuerung ohne Gateway-Freigabe: {controllable_ui - allowed}"


def test_dashboard_macros_only_reference_controllable_services():
    allowed = set(_module_dict("auth-gateway/app.py", "_CONTROLLABLE"))
    macros = json.load(open(os.path.join(REPO_ROOT, "dashboard/macros.json"), encoding="utf-8"))["macros"]
    for macro in macros:
        for action in macro["actions"]:
            assert action["service"] in allowed, f"Macro {macro['id']}: {action['service']} nicht steuerbar"


def test_save_resources_macro_stops_on_demand_api_services():
    macros = {m["id"]: m for m in json.load(open(os.path.join(REPO_ROOT, "dashboard/macros.json"), encoding="utf-8"))["macros"]}
    stopped = {a["service"] for a in macros["save-resources"]["actions"] if a["action"] == "stop"}
    assert {"ocr-service", "tts-service"} <= stopped


# --------------------------------------------------------------------------
# 3. n8n-Workflows
# --------------------------------------------------------------------------

@pytest.mark.parametrize("path", _active_workflows(), ids=os.path.basename)
def test_workflow_is_valid_json_with_nodes(path):
    data = json.load(open(path, encoding="utf-8"))
    if "nodes" not in data:
        pytest.skip("kein Workflow-Export")
    assert data["nodes"], "keine Nodes"


@pytest.mark.parametrize("path", _active_workflows(), ids=os.path.basename)
def test_workflow_connections_reference_node_names(path):
    """n8n loest Verbindungen ueber Node-NAMEN auf. Bei IDs importiert n8n den Workflow ohne Kanten."""
    data = json.load(open(path, encoding="utf-8"))
    if "nodes" not in data:
        pytest.skip("kein Workflow-Export")
    names = {n["name"] for n in data["nodes"]}
    assert len(names) == len(data["nodes"]), "doppelte Node-Namen"
    sources = set(data.get("connections", {}))
    targets = {
        c["node"]
        for outs in data.get("connections", {}).values()
        for branches in outs.values()
        for branch in branches
        for c in branch
    }
    assert sources <= names, f"Verbindungs-Quellen ohne Node: {sources - names}"
    assert targets <= names, f"Verbindungs-Ziele ohne Node: {targets - names}"


@pytest.mark.parametrize("path", _active_workflows(), ids=os.path.basename)
def test_workflow_code_node_references_use_node_names(path):
    """$('...') in Code-Nodes und Expressions muss einen existierenden Node-Namen tragen."""
    data = json.load(open(path, encoding="utf-8"))
    if "nodes" not in data:
        pytest.skip("kein Workflow-Export")
    names = {n["name"] for n in data["nodes"]}
    blob = json.dumps([n.get("parameters", {}) for n in data["nodes"]])
    for ref in re.findall(r"\$\(\\?['\"]([^'\"\\]+)\\?['\"]\)", blob):
        assert ref in names, f"$('{ref}') verweist auf keinen Node"


def _http_urls(data):
    for node in data.get("nodes", []):
        if not node["type"].endswith("httpRequest"):
            continue
        url = node.get("parameters", {}).get("url", "")
        if isinstance(url, str) and url:
            yield node["name"], url.lstrip("=")


@pytest.mark.parametrize("path", _active_workflows(), ids=os.path.basename)
def test_workflow_http_targets_resolve_inside_stack(path):
    services = _load_compose()
    stack_ports = {p for svc in services.values() for p in _service_ports(svc)}
    data = json.load(open(path, encoding="utf-8"))
    for node_name, url in _http_urls(data):
        m = re.match(r"https?://([^/:{]+)(?::(\d+))?", url)
        if not m:
            continue
        host, port = m.group(1), int(m.group(2)) if m.group(2) else None
        if host in ("localhost", "127.0.0.1", "host.docker.internal"):
            if port in HOST_SIDE_PORTS or port in SELF_PORTS:
                continue
            assert port not in stack_ports, (
                f"{node_name}: {url} zeigt auf einen Stack-Port ueber {host}; im n8n-Container "
                f"nicht erreichbar, Servicenamen verwenden"
            )
        elif host in services and port is not None:
            assert port in _service_ports(services[host]), (
                f"{node_name}: {host} exponiert Port {port} nicht (hat {_service_ports(services[host])})"
            )


def test_pdf_smart_subflow_uses_nlp_service_only():
    data = json.load(open(os.path.join(WORKFLOW_DIR, "pdf-smart-processing-subflow.json"), encoding="utf-8"))
    urls = [u for _, u in _http_urls(data)]
    assert urls == ["http://python-nlp-service:5000/pdf/extract"]
    methods = {n.get("parameters", {}).get("method") for n in data["nodes"] if n["type"].endswith("httpRequest")}
    assert methods == {"POST"}


def test_ocr_workflow_targets_on_demand_ocr_service():
    data = json.load(open(os.path.join(WORKFLOW_DIR, "ocr-processing-workflow.json"), encoding="utf-8"))
    urls = [u for _, u in _http_urls(data)]
    assert urls and all(u.startswith("http://ocr-service:8002/") for u in urls)


# --------------------------------------------------------------------------
# 4. Deaktivierte Workflows
# --------------------------------------------------------------------------

@pytest.mark.parametrize("name", ["pdf-ocr-subflow.json", "pdf-invoice-processing-workflow.json"])
def test_disabled_workflows_not_in_default_import_dir(name):
    assert not os.path.exists(os.path.join(WORKFLOW_DIR, name))
    assert os.path.exists(os.path.join(WORKFLOW_DIR, "_deaktiviert", name))
