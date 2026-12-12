# ADR 0007: Komponenten-Releases plus geprüftes Stack-Release

- Status: Akzeptiert
- Datum: 2026-08-03

## Entscheidung

Jede eigene Komponente besitzt eine eigene SemVer-Version. Zusätzlich existiert
ein geprüftes Gesamt-Stack-Release mit Release-Manifest.

- monatliches Stack-Release
- Security-Hotfixes unabhängig
- tägliche CVE- und Update-Prüfung
- wöchentlicher vollständiger Rebuild aller Custom Images
- kein automatisches Produktionsdeployment
- keine produktiven `latest`-Tags

## Ausnahme n8n (2026-12-12)

`n8nio/n8n` und `n8nio/runners` laufen auf dem gleitenden Major-Tag `:2` und
werden nachts automatisch aktualisiert (`scripts/n8n-auto-update.sh`,
LaunchAgent `de.lupus.n8n-auto-update`). Grund: n8n veröffentlicht mehrmals pro
Woche Patch-Releases, manuelles Nachziehen lief wiederholt hinterher. Die
Kontrollen dieser ADR werden im Skript abgebildet: DB-Dump vor jedem Update,
Versionsgleichheit n8n/runners, Abgleich der Runner-Konfiguration,
Healthcheck. Major-Sprünge (v3) bleiben manuell. Alle anderen Images bleiben
exakt gepinnt.

## Folgen

Sicherheitsupdates können schnell vorbereitet werden. Produktionsfreigabe,
Backupprüfung, Migrationen, Smoke-Test und Rollback bleiben kontrolliert.
