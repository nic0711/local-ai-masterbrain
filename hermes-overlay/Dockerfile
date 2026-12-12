# Overlay ueber dem unveraenderten Hermes-Upstream-Build (Submodule hermes-agent/):
# hebt Python-Abhaengigkeiten mit behebbaren CVEs auf Mindestversionen (pins.txt,
# nie Downgrade) und spielt Debian-Sicherheitsupdates ein, ohne das Submodule zu
# aendern. Bei einem Submodule-Bump zeigt das Build-Log, welche Pins noch greifen.
FROM base
USER root
COPY pins.txt apply-pins.py /tmp/overlay/
RUN /opt/hermes/.venv/bin/python /tmp/overlay/apply-pins.py /tmp/overlay/pins.txt && \
    rm -rf /tmp/overlay
RUN apt-get -o Acquire::Retries=3 update && \
    apt-get -o Acquire::Retries=3 upgrade -y --no-install-recommends && \
    rm -rf /var/lib/apt/lists/*
