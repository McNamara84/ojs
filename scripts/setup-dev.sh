#!/usr/bin/env bash
# Einmaliges (idempotentes) Setup der lokalen OJS-Entwicklungsumgebung in WSL.
#
#   scripts/setup-dev.sh                Setup, ohne den Stack zu starten
#   scripts/setup-dev.sh --start        Setup und danach den Stack starten
#   scripts/setup-dev.sh --sync-source  nur den OJS-Code aus dem laufenden Container
#                                       nach ./ojs-src kopieren (Xdebug-Path-Mapping)
#
# Ablauf:
#   1. Prueft, ob Docker laeuft und die Host-Ports frei sind.
#   2. Erzeugt .env aus .env.example mit zufaelligen Passwoertern (falls nicht vorhanden).
#   3. Baut das OJS-Image (offizielles PKP-Image + Xdebug).
#   4. Erzeugt docker/ojs/config.inc.php aus dem Template des Images (falls nicht vorhanden)
#      und macht www-data (Webserver im Container) zum Eigentuemer, die eigene Gruppe darf mitschreiben.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

config=docker/ojs/config.inc.php
start=false
sync_source=false

schritt() { printf '\033[36m==> %s\033[0m\n' "$*"; }
abbruch() { printf 'Abbruch: %s\n' "$*" >&2; exit 1; }
compose() { docker compose -f docker-compose.dev.yml "$@"; }
laeuft() { [ -n "$(compose ps -q --status running "$1" 2>/dev/null)" ]; }
zufallswert() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

# Liest einen Wert aus .env. Leere oder fehlende Werte fallen auf denselben
# Standard zurueck wie ${VAR:-default} in docker-compose.dev.yml.
env_wert() {
    local wert
    wert=$(sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" .env | tail -n 1 | sed -E 's/[[:space:]]+$//; s/^"(.*)"$/\1/')
    printf '%s' "${wert:-${2:-}}"
}

# Setzt "key = value" in einer INI-Sektion der Datei $ini. Bevorzugt eine aktive Zeile,
# sonst wird eine auskommentierte ersetzt, sonst direkt nach dem Sektionskopf eingefuegt.
setze_ini() {
    INI_SEKTION="[$1]" INI_KEY=$2 INI_ZEILE="$2 = $3" awk '
        { zeile[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                kopf = zeile[i]
                gsub(/^[ \t]+|[ \t]+$/, "", kopf)
                if (!anfang) { if (kopf == ENVIRON["INI_SEKTION"]) anfang = i; continue }
                if (kopf ~ /^\[/) break
                if (!aktiv && kopf ~ ("^" ENVIRON["INI_KEY"] "[ \t]*=")) aktiv = i
                if (!kommentar && kopf ~ ("^;[ \t]*" ENVIRON["INI_KEY"] "[ \t]*=")) kommentar = i
            }
            if (!anfang) exit 1
            ziel = aktiv ? aktiv : kommentar
            for (i = 1; i <= NR; i++) {
                print (i == ziel ? ENVIRON["INI_ZEILE"] : zeile[i])
                if (!ziel && i == anfang) print ENVIRON["INI_ZEILE"]
            }
        }' "$ini" > "$ini.neu" || abbruch "Sektion [$1] nicht im Config-Template gefunden."
    mv "$ini.neu" "$ini"
}

for argument in "$@"; do
    case $argument in
        --start) start=true ;;
        --sync-source) sync_source=true ;;
        -h | --help) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) abbruch "Unbekannte Option: $argument (siehe --help)" ;;
    esac
done

# --- 1. Docker pruefen ---------------------------------------------------------
case $PWD in
    /mnt/*) abbruch "$PWD liegt auf einem Windows-Laufwerk. Bitte im Linux-Dateisystem klonen, z. B. nach ~/src/ojs." ;;
esac

schritt 'Pruefe Docker ...'
docker info >/dev/null 2>&1 || abbruch 'Docker antwortet nicht. Starten mit: sudo systemctl start docker'

# --- Nur Code-Sync -------------------------------------------------------------
if $sync_source; then
    laeuft ojs-app || abbruch 'ojs-app laeuft nicht. Erst starten: docker compose -f docker-compose.dev.yml up -d'
    schritt 'Kopiere OJS-Code aus dem Container nach ojs-src ...'
    rm -rf ojs-src
    compose cp ojs-app:/var/www/html ojs-src
    schritt 'Fertig. ojs-src ist eine reine Referenzkopie (Aenderungen dort wirken NICHT im Container).'
    exit 0
fi

# --- 2. .env erzeugen ----------------------------------------------------------
if [ -f .env ]; then
    schritt '.env existiert bereits - bleibt unveraendert.'
else
    schritt '.env aus .env.example erzeugen (zufaellige Passwoerter) ...'
    (
        umask 077
        sed -e "s/^DB_PASSWORD=.*/DB_PASSWORD=$(zufallswert)/" \
            -e "s/^DB_ROOT_PASSWORD=.*/DB_ROOT_PASSWORD=$(zufallswert)/" .env.example > .env
    )
fi
ojs_port=$(env_wert OJS_HTTP_PORT 8081)
mailpit_port=$(env_wert MAILPIT_HTTP_PORT 8025)
base_url=$(env_wert OJS_BASE_URL "http://localhost:$ojs_port")
image=ojs-dev:$(env_wert OJS_IMAGE_TAG 3_5_0-5)

# --- Ports pruefen -------------------------------------------------------------
# Ein Port wird nur geprueft, wenn der eigene Dienst ihn nicht schon belegt.
schritt 'Pruefe freie Host-Ports ...'
for eintrag in "OJS_HTTP_PORT $ojs_port ojs-app" "MAILPIT_HTTP_PORT $mailpit_port ojs-mailpit"; do
    read -r name port dienst <<<"$eintrag"
    if ! laeuft "$dienst" && [ -n "$(ss -Hltn "sport = :$port")" ]; then
        abbruch "Port $port ($name) ist bereits belegt. Anderes Projekt stoppen oder den Port in .env aendern."
    fi
done

# --- 3. Image bauen ------------------------------------------------------------
schritt 'Baue OJS-Image (pkpofficial/ojs + Xdebug) ...'
compose pull ojs-db ojs-mailpit
compose build --pull ojs-app

# --- 4. config.inc.php erzeugen ------------------------------------------------
# Startet man den Stack ohne dieses Skript, legt Docker fuer die fehlende
# Bind-Mount-Quelle ein leeres Verzeichnis an - das muss weg.
if [ -d "$config" ]; then
    schritt "Entferne von Docker angelegtes Verzeichnis $config ..."
    if laeuft ojs-app; then compose stop ojs-app; fi
    rmdir "$config" || abbruch "$config ist ein nicht-leeres Verzeichnis. Bitte pruefen und manuell entfernen."
fi

if [ -f "$config" ]; then
    schritt "$config existiert bereits - Inhalt bleibt unveraendert."
else
    schritt "Erzeuge $config aus dem Image-Template ..."
    arbeit=$(mktemp -d)
    trap 'rm -rf -- "$arbeit"' EXIT
    ini=$arbeit/config.inc.php
    docker run --rm --entrypoint cat "$image" /var/www/html/config.TEMPLATE.inc.php > "$ini"

    setze_ini general base_url "\"$base_url\""
    setze_ini general restful_urls On
    setze_ini general trust_x_forwarded_for Off
    setze_ini general time_zone "\"$(env_wert TZ Europe/Berlin)\""

    setze_ini database driver mysqli
    setze_ini database host ojs-db
    setze_ini database username "$(env_wert DB_USER)"
    setze_ini database password "$(env_wert DB_PASSWORD)"
    setze_ini database name "$(env_wert DB_NAME)"

    setze_ini files files_dir /var/www/files

    setze_ini email default smtp
    setze_ini email smtp On
    setze_ini email smtp_server ojs-mailpit
    setze_ini email smtp_port 1025

    setze_ini debug show_stacktrace On
    # Nicht im HTML ausgeben: Deprecations aus dem OJS-Kern wuerden sonst vor dem
    # Doctype landen (headers already sent, Quirks-Mode, TinyMCE startet nicht).
    # PHP-Fehler landen weiterhin vollstaendig in: docker compose logs ojs-app
    setze_ini debug display_errors Off

    install -m 600 "$ini" "$config"
fi

# Der Web-Installer schreibt als www-data in die Datei. Gruppenrechte reichen dafuer nicht:
# /var/www/html ist sticky + world-writable, und fs.protected_regular erlaubt dort nur dem
# Eigentuemer das Schreiben. Die eigene Gruppe behaelt Zugriff, um die Datei zu bearbeiten.
# Den Eigentuemer setzt root im Container, damit kein sudo noetig ist.
docker run --rm --user root --entrypoint sh -v "$PWD/$config:/config.inc.php" "$image" \
    -c "chown www-data:$(id -g) /config.inc.php && chmod 660 /config.inc.php"

# --- 5. Optional starten -------------------------------------------------------
if $start; then
    schritt 'Starte Stack ...'
    compose up -d --wait
fi

cat <<ENDE

OJS:     http://localhost:$ojs_port
Mailpit: http://localhost:$mailpit_port

Web-Installer: Datenbank-Host "ojs-db", Zugangsdaten stehen in .env (DB_USER / DB_PASSWORD / DB_NAME).
Nach der Installation fuer Xdebug: bash scripts/setup-dev.sh --sync-source
ENDE
