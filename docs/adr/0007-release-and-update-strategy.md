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

`n8nio/n8n` und `n8nio/runners` werden nachts automatisch auf die neueste
2.x-Version gehoben (`scripts/n8n-auto-update.sh`, LaunchAgent
`de.lupus.n8n-auto-update`), ohne PR und ohne manuelle Freigabe. Grund: n8n
veröffentlicht mehrmals pro Woche Patch-Releases, manuelles Nachziehen lief
wiederholt hinterher. Die Kontrollen dieser ADR bildet das Skript ab:

- Karenzzeit: nur Versionen, die seit mindestens 3 Tagen veröffentlicht sind
  (Schutz vor kompromittierten oder fehlerhaften Releases)
- Digest-Pinning: Version und Digest aus Docker Hub stehen in `.env`
  (`N8N_IMAGE`, `N8N_RUNNERS_IMAGE`), Pull und Start nur per Digest
- CVE-Gate: Trivy, Abbruch bei neuen CRITICAL-Funden gegenüber dem laufenden Image
- DB-Dump vor jedem Update, Healthcheck danach

Restrisiko: Ein kompromittiertes Release, das länger als die Karenzzeit
unentdeckt bleibt und keine bekannte CVE enthält, wird eingespielt.
Major-Sprünge (v3) bleiben manuell. Alle anderen Images bleiben exakt gepinnt.

## Folgen

Sicherheitsupdates können schnell vorbereitet werden. Produktionsfreigabe,
Backupprüfung, Migrationen, Smoke-Test und Rollback bleiben kontrolliert.
