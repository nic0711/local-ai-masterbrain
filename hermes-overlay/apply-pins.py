"""Hebt Pakete aus pins.txt an, wenn die installierte Version aelter ist.

Nicht installierte Pakete werden uebersprungen (Upstream nutzt sie nicht mehr).
Aufruf mit dem Python der Hermes-venv; installiert per uv ohne Abhaengigkeiten.
"""
import re
import subprocess
import sys
from importlib.metadata import PackageNotFoundError, version


def key(v):
    return tuple(int(p) for p in re.findall(r"\d+", v))


targets = []
for line in open(sys.argv[1]):
    line = line.split("#", 1)[0].strip()
    if not line:
        continue
    name, pin = line.split("==")
    try:
        installed = version(name)
    except PackageNotFoundError:
        print(f"{name}: nicht installiert, uebersprungen")
        continue
    if key(installed) < key(pin):
        print(f"{name}: {installed} -> {pin}")
        targets.append(f"{name}=={pin}")
    else:
        print(f"{name}: {installed} (>= {pin}), unveraendert")

if targets:
    subprocess.run(
        ["uv", "pip", "install", "--python", sys.executable, "--no-cache-dir", "--no-deps", *targets],
        check=True,
    )
