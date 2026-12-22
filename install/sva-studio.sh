#!/usr/bin/env bash
# =============================================================================
#  🏛️  SVA Studio – One-Click-Installer (Proxmox VE, LXC)
#  Installer-Repo: https://github.com/HatchetMan111/SvaStudioServer
#  Upstream:       https://github.com/smart-village-solutions/sva-studio (EUPL-1.2)
#
#  Installiert SVA Studio (Stadt-CMS / Content-Hub der Smart Village App) als
#  unprivilegierten LXC-Container mit Docker Compose:
#    - Offizielles Upstream-Image von GHCR (Passend zum GitHub-Release-Tag)
#    - PostgreSQL 16 + Redis 7
#    - Eingebetteter Keycloak 26.7.2 (OIDC) inkl. automatisch angelegtem
#      Plattform-Realm, Login-Client, IAM-Service-Account, Provisioner-Client
#      (master) und Plattform-Admin mit Rolle instance_registry_admin
#    - Migrationen + Bootstrap-Jobs aus dem Upstream-Image
#    - Root-Host auf http://<CT-IP>:3000; Tenant-Hosts <id>.<parent-domain>:3000
#      (Default-Parent-Domain sva.local, Default-Instanz demo)
#
#  Installation auf dem Proxmox-Host als root:
#    bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 126 --ip 10.120.1.150/24 --gateway 10.120.1.1
#    ... " --update | ... " --status | ... " --uninstall --yes | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="SVA Studio"
APP_SLUG="sva-studio"
UPSTREAM_OWNER="smart-village-solutions"
UPSTREAM_REPO="sva-studio"
UPSTREAM_LICENSE="EUPL-1.2"
FALLBACK_RELEASE_TAG="studio-v1.9.0"
KEYCLOAK_IMAGE_TAG="${KEYCLOAK_IMAGE_TAG:-26.7.2}"

# Pfade (per env überschreibbar – der Mock-Harness nutzt das)
APP_DIR="${APP_DIR:-/opt/sva-studio}"
UPSTREAM_DIR="${APP_DIR}/upstream"
SERVICE_NAME="${SERVICE_NAME:-sva-studio}"
UNIT_PATH="${UNIT_PATH:-/etc/systemd/system/sva-studio.service}"
CRED_FILE="${CRED_FILE:-/opt/sva-studio/credentials.txt}"
HEALTH_PATH="/health/live"
READY_PATH="/health/ready"

# Host-/CT-Einstellungen
CT_ID="${CT_ID:-${CTID:-}}"              # leer = nächste freie ID
CT_HOSTNAME="${CT_HOSTNAME:-$APP_SLUG}"
CT_STORAGE="${CT_STORAGE:-${STORAGE:-}}" # leer = automatisch (Reserve-Regel)
CT_ROOTFS="${CT_ROOTFS:-${DISK:-12}}"    # GB – OS + Docker + Images + Daten
CT_CORES="${CT_CORES:-${CPU:-2}}"        # vCPU – App, Provisioner, Keycloak, DB, Redis
CT_MEMORY="${CT_MEMORY:-${RAM:-4096}}"   # MB – App (≤1,5G) + Keycloak + Postgres + Redis
CT_SWAP="${CT_SWAP:-${SWAP:-2048}}"      # MB
CT_BRIDGE="${CT_BRIDGE:-${BRIDGE:-vmbr0}}"
CT_IP="${CT_IP:-${STATIC_IP:-dhcp}}"     # dhcp oder CIDR
CT_GATEWAY="${CT_GATEWAY:-${GATEWAY:-}}"
CT_PASSWORD="${CT_PASSWORD:-}"           # leer = generieren
UNPRIV="${UNPRIV:-1}"

# App-/Netzwerkeinstellungen
APP_PORT="${APP_PORT:-3000}"             # Root-UI + Tenant-UI
KEYCLOAK_PORT="${KEYCLOAK_PORT:-8443}"   # Keycloak HTTPS (Browser-Login + Admin-API)
INSTANCE_ID="${INSTANCE_ID:-demo}"       # erlaubte Standard-Instanz (DNS-Label)
TENANT_PARENT_DOMAIN="${TENANT_PARENT_DOMAIN:-sva.local}"
SVA_VERSION="${SVA_VERSION:-}"           # leer = neuestes GitHub-Release

# Aktionen
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
ASSUME_YES=false
EXPLICIT_YES=false
NON_INTERACTIVE=false
INTERACTIVE=false
FORCE=false

RESOLVED_TAG=""
RESOLVED_IMAGE_TAG=""
CT_IP_RESOLVED=""
TEMPLATE_VOLID=""
TPL_STORAGE=""
TMP_DIR=""

# Secrets (fresh install oder aus bestehender .env geladen)
POSTGRES_USER="sva"
POSTGRES_DB="sva_studio"
POSTGRES_PASSWORD=""
KC_DB_USER="keycloak"
KC_DB_PASSWORD=""
KEYCLOAK_ADMIN_USERNAME="admin"
KEYCLOAK_ADMIN_PASSWORD=""
APP_DB_USER="sva_app"
APP_DB_PASSWORD=""
STUDIO_JOB_WORKER_DB_USER="sva_job_worker"
STUDIO_JOB_WORKER_DB_PASSWORD=""
WASTE_DATABASE_PROVISIONER_USER="sva_waste_provisioner"
WASTE_DATABASE_PROVISIONER_PASSWORD=""
REDIS_PASSWORD=""
REDIS_SNAPSHOT_HMAC_SECRET=""
ENCRYPTION_KEY=""
IAM_PII_KEYRING_JSON=""
SVA_AUTH_CLIENT_SECRET=""
SVA_AUTH_STATE_SECRET=""
KEYCLOAK_ADMIN_CLIENT_SECRET=""
KEYCLOAK_PROVISIONER_CLIENT_SECRET=""
STUDIO_ADMIN_USERNAME="admin"
STUDIO_ADMIN_EMAIL="admin@example.org"
STUDIO_ADMIN_PASSWORD=""
PUBLIC_BASE_URL=""
ROOT_HOST=""
KEYCLOAK_PUBLIC_URL=""
ENV_CONTENT=""

# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar.
# shellcheck disable=SC2016
ONE_LINER='bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

dump_ct_diagnostics() {
    [[ -n "${CT_ID:-}" ]] || return 0
    pct status "$CT_ID" &>/dev/null || return 0
    info "Container-Diagnose (Stack, Jobs, Logs):"
    pct exec "$CT_ID" -- bash -c "
        cd '${APP_DIR}' 2>/dev/null || exit 0
        echo '--- docker compose ps -a ---'
        timeout 20 docker compose --profile jobs ps -a 2>&1 || true
        echo '--- docker compose logs (letzte 40 Zeilen je Dienst) ---'
        for svc in postgres redis keycloak migrate bootstrap app provisioner; do
            echo \"### \$svc\"
            timeout 20 docker compose --profile jobs logs --tail 40 \"\$svc\" 2>&1 || true
        done
        echo '--- systemctl status ${SERVICE_NAME} ---'
        systemctl status '${SERVICE_NAME}' --no-pager -l 2>&1 | tail -n 15 || true
        echo '--- /var/log/${APP_SLUG}-setup.log ---'
        tail -n 25 '/var/log/${APP_SLUG}-setup.log' 2>/dev/null || true
    " 2>/dev/null | sed 's/^/    /' || true
}

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    dump_ct_diagnostics
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
        info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
    fi
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# Debug-Modus schon vor dem Argument-Parsen (bash -c setzt $0 auf "--debug")
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfe ──────────────────────────────────────────────────────────────────
print_help() {
    cat <<EOF
SvaStudioServer-Installer v${INSTALLER_VERSION} (Proxmox VE, LXC)

Installiert ${APP_NAME} (${UPSTREAM_OWNER}/${UPSTREAM_REPO}, ${UPSTREAM_LICENSE}) als
unprivilegierten LXC-Container mit Docker Compose:
App + PostgreSQL + Redis + eingebettetem Keycloak (OIDC) + Provisioner.

Aufruf:
  bash $0 [Optionen]

Aktionen:
  --update             Vorhandene Installation aktualisieren (Images, Migrationen, Neustart)
  --status             Zustand, Health-Checks, Version und URLs anzeigen
  --uninstall          Container + Daten löschen (braucht --yes)
  --debug              Vollständiger bash -x-Trace
  --yes, -y            Keine Rückfragen; Defaults/Umgebungsvariablen verwenden
  --non-interactive    Wie --yes (Automation)
  --force              Bestehende Installation ohne Rückfrage aktualisieren/fortsetzen
  -h, --help           Diese Hilfe

Container:
  --id, --ctid <ID>    CT-ID (Default: nächste freie ID)
  --hostname <NAME>    Hostname im CT (Default: ${APP_SLUG})
  --storage <NAME>     Storage für rootfs (Default: Thin-Pool mit Reserve, sonst dir)
  --rootfs <GB>        Disk-Größe (Default: ${CT_ROOTFS} GB, min. 10)
  --cores <N>          CPU-Kerne (Default: ${CT_CORES})
  --memory <MB>        RAM (Default: ${CT_MEMORY} MB, min. 2048)
  --swap <MB>          Swap (Default: ${CT_SWAP} MB)
  --bridge <BR>        Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip <CIDR|dhcp>     IP-Adresse (Default: dhcp)
  --gateway <IP>       Gateway (bei statischer IP)
  --password <PW>      Root-Passwort im CT (Default: generieren)
  --privileged         Privilegierten Container erstellen (nicht empfohlen)

SVA Studio:
  --port <PORT>        App-Port im LAN (Default: ${APP_PORT})
  --keycloak-port <P>  Keycloak-HTTPS-Port im LAN (Default: ${KEYCLOAK_PORT})
  --instance-id <ID>   Erlaubte Standard-Tenant-ID (Default: ${INSTANCE_ID})
  --parent-domain <D>  Tenant-Parent-Domain (Default: ${TENANT_PARENT_DOMAIN})
  --version <TAG>      Upstream-Release-Tag (Default: neuestes GitHub-Release)

Beispiel (LAN, DHCP):
  ${ONE_LINER} --id 126

Nach der Installation:
  Root-UI       : https://<CT-IP>
  Tenant-UI     : https://${INSTANCE_ID}.${TENANT_PARENT_DOMAIN}  (DNS/hosts-Eintrag auf CT-IP)
  Keycloak      : https://<CT-IP>:${KEYCLOAK_PORT}  (selbstsigniert, Browser-Warnung bestätigen)
  Zugangsdaten  : ${CRED_FILE} im Container
EOF
}

# ── Argumente parsen ────────────────────────────────────────────────────────
parse_args() {
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0 arg
    while [[ $i -lt ${#args[@]} ]]; do
        arg="${args[$i]}"
        case "$arg" in
            --id|--ctid)        CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)         CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)          CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs|--disk)    CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores|cpu)        CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory|ram)       CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)             CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)           CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)               CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)          CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)         CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)             APP_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --keycloak-port)    KEYCLOAK_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --instance-id)      INSTANCE_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --parent-domain)    TENANT_PARENT_DOMAIN="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)          SVA_VERSION="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --privileged)       UNPRIV=0; i=$((i+1)) ;;
            --force)            FORCE=true; i=$((i+1)) ;;
            --yes|-y)           ASSUME_YES=true; EXPLICIT_YES=true; i=$((i+1)) ;;
            --non-interactive)  NON_INTERACTIVE=true; ASSUME_YES=true; i=$((i+1)) ;;
            --update)           UPDATE=true; i=$((i+1)) ;;
            --uninstall)        UNINSTALL=true; i=$((i+1)) ;;
            --status)           STATUS_CHECK=true; i=$((i+1)) ;;
            --debug|-x)         set -x; i=$((i+1)) ;;
            --)                 i=$((i+1)) ;;
            --help|-h)          print_help; exit 0 ;;
            *)
                if [[ "$arg" =~ ^[0-9]+$ ]]; then
                    die "Unerwartetes Argument '${arg}'. Container-ID bitte mit --id ${arg} angeben."
                fi
                die "Unbekannte Option: ${arg}  (--help zeigt alle Optionen)" ;;
        esac
    done

    local actions=0
    [[ "$UPDATE" == "true" ]] && actions=$((actions + 1))
    [[ "$UNINSTALL" == "true" ]] && actions=$((actions + 1))
    [[ "$STATUS_CHECK" == "true" ]] && actions=$((actions + 1))
    if [[ $actions -gt 1 ]]; then
        die "--update, --uninstall und --status schließen sich gegenseitig aus."
    fi
}

# ── Validierung ─────────────────────────────────────────────────────────────
validate_options() {
    for p in "$CT_ROOTFS" "$CT_CORES" "$CT_MEMORY" "$CT_SWAP" "$APP_PORT" "$KEYCLOAK_PORT"; do
        [[ "$p" =~ ^[0-9]+$ ]] || die "Ungültiger Zahlenwert: '${p}'"
    done
    ((CT_ROOTFS >= 10)) || die "--rootfs: mindestens 10 GB (OS + Docker + Images + Daten)."
    ((CT_MEMORY >= 2048)) || die "--memory: mindestens 2048 MB (Keycloak + Postgres + App; empfohlen 4096)."
    ((CT_MEMORY >= 4096)) || warn "--memory ${CT_MEMORY} MB ist knapp; empfohlen sind 4096 MB (Keycloak + Postgres + Node-App)."
    ((CT_CORES >= 1 && CT_CORES <= 64)) || die "--cores: zwischen 1 und 64."
    ((APP_PORT >= 1024 && APP_PORT <= 65535)) || die "--port: 1024–65535 erwartet."
    ((KEYCLOAK_PORT >= 1024 && KEYCLOAK_PORT <= 65535)) || die "--keycloak-port: 1024–65535 erwartet."
    [[ "$APP_PORT" != "$KEYCLOAK_PORT" ]] || die "--port und --keycloak-port dürfen nicht identisch sein."
    [[ "$UNPRIV" == "0" || "$UNPRIV" == "1" ]] || die "UNPRIV muss 0 oder 1 sein."
    [[ "$INSTANCE_ID" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--instance-id: lowercase DNS-Label erwartet (z. B. demo)."
    [[ "$INSTANCE_ID" != "studio" && "$INSTANCE_ID" != "auth" ]] || die "--instance-id: 'studio' und 'auth' sind reserviert."
    [[ "$TENANT_PARENT_DOMAIN" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || die "--parent-domain: Domain mit mindestens zwei Labels erwartet (z. B. sva.local)."
    [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--hostname: lowercase DNS-Label erwartet."
    if [[ "$CT_IP" != "dhcp" ]]; then
        if [[ ! "$CT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]{1,2}$ ]]; then
            die "--ip erwartet 'dhcp' oder CIDR wie 10.120.1.150/24 (erhalten: '${CT_IP}')."
        fi
        local _ip4="${CT_IP%/*}" _prefix="${CT_IP#*/}" _oct
        (( _prefix >= 1 && _prefix <= 32 )) || die "--ip: Präfix muss zwischen 1 und 32 liegen (erhalten: '${CT_IP}')."
        IFS='.' read -r -a _octs <<< "$_ip4"
        for _oct in "${_octs[@]}"; do
            (( 10#$_oct <= 255 )) || die "--ip: ungültige IPv4-Adresse '${_ip4}'."
        done
    fi
    if [[ -n "$CT_GATEWAY" ]]; then
        if [[ ! "$CT_GATEWAY" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            die "Ungültiges Gateway '${CT_GATEWAY}'."
        fi
        local _gw_oct
        IFS='.' read -r -a _gw_octs <<< "$CT_GATEWAY"
        for _gw_oct in "${_gw_octs[@]}"; do
            (( 10#$_gw_oct <= 255 )) || die "Ungültiges Gateway '${CT_GATEWAY}'."
        done
    fi
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
    local prompt="$1" default="$2" __var="$3" answer=""
    if [[ "$INTERACTIVE" != "1" || "$ASSUME_YES" == "true" || "$NON_INTERACTIVE" == "true" ]]; then
        printf -v "$__var" '%s' "$default"
        return
    fi
    if [[ -n "$default" ]]; then
        read -erp "${prompt} [${default}]: " answer || true
    else
        read -erp "${prompt}: " answer || true
    fi
    printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
    local prompt="$1" default="${2:-n}" answer=""
    if [[ "$INTERACTIVE" != "1" || "$ASSUME_YES" == "true" || "$NON_INTERACTIVE" == "true" ]]; then
        [[ "$default" == "y" ]]
        return
    fi
    if [[ "$default" == "y" ]]; then
        read -r -p "${prompt} [J/n]: " answer || true
        answer="${answer:-j}"
    else
        read -r -p "${prompt} [j/N]: " answer || true
        answer="${answer:-n}"
    fi
    [[ "$answer" =~ ^[jJyY]$ ]]
}

prompt_install() {
    [[ "$INTERACTIVE" == "1" ]] || return 0
    header "Installations-Parameter (Enter übernimmt den Vorschlag)"
    [[ -n "$CT_ID" ]] || CT_ID=$(find_free_id)
    ask "Container-ID" "$CT_ID" CT_ID
    ask "CPU-Kerne" "$CT_CORES" CT_CORES
    ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
    ask "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
    ask "App-Port im LAN" "$APP_PORT" APP_PORT
    ask "Keycloak-Port im LAN" "$KEYCLOAK_PORT" KEYCLOAK_PORT
    ask "Standard-Tenant-ID" "$INSTANCE_ID" INSTANCE_ID
    ask "Tenant-Parent-Domain" "$TENANT_PARENT_DOMAIN" TENANT_PARENT_DOMAIN
    local ip_default="$CT_IP" ip_answer=""
    [[ "$ip_default" == "dhcp" ]] && ip_default=""
    ask "Statische IP (CIDR, leer = DHCP)" "$ip_default" ip_answer
    if [[ -n "$ip_answer" ]]; then
        CT_IP="$ip_answer"
        ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
    else
        CT_IP="dhcp"
    fi
    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
        UNPRIV=1
    else
        UNPRIV=0
        warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi
    ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
}

# ── Host-Voraussetzungen ────────────────────────────────────────────────────
require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "Bitte als root auf dem Proxmox-VE-Host ausführen (Proxmox-Shell oder sudo -i)."
    fi
    command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
    command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
    command -v openssl >/dev/null 2>&1 || die "openssl nicht gefunden."
    command -v curl >/dev/null 2>&1 || die "curl nicht gefunden."
    command -v jq >/dev/null 2>&1 || die "jq nicht gefunden."
    command -v git >/dev/null 2>&1 || die "git nicht gefunden."
    if [[ "$(uname -m)" != "x86_64" && "$(uname -m)" != "amd64" ]]; then
        die "Das Upstream-Image von ${APP_NAME} ist nur für amd64 verfügbar (Host: $(uname -m))."
    fi
}

find_free_id() {
    local id
    id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
    [[ "$id" =~ ^[0-9]+$ ]] || id=100
    while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
        id=$((id + 1))
    done
    echo "$id"
}

ct_hostname_of() {
    pct config "$1" 2>/dev/null | awk -F': ' '$1=="hostname"{print $2; exit}' || true
}

find_ct_id_by_hostname() {
    local id host
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"; return 0
    fi
    for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        host=$(ct_hostname_of "$id")
        if [[ "$host" == "$CT_HOSTNAME" ]]; then
            echo "$id"; return 0
        fi
    done
}

resolve_ct_id() {
    [[ -n "$CT_ID" ]] && return 0
    CT_ID=$(find_ct_id_by_hostname)
    [[ -n "$CT_ID" ]] || die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden. Bitte --id <CTID> angeben."
}

ct_is_sva() {
    local id="$1" host desc
    host=$(ct_hostname_of "$id")
    desc=$(pct config "$id" 2>/dev/null | awk -F': ' '$1=="description"{print $2}' || true)
    [[ "$host" == "$CT_HOSTNAME" || "$desc" == *"SVA Studio"* ]]
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
storage_rows() {
    # Ausgabe: name type avail_gb total_gb (nur aktive rootdir-Storages)
    local out header kib=0 line
    out=$(pvesm status --content rootdir 2>/dev/null || pvesm status 2>/dev/null || true)
    header=$(printf '%s\n' "$out" | head -n1)
    [[ "$header" == *KiB* ]] && kib=1
    printf '%s\n' "$out" | awk -v kib="$kib" '
        NR==1 { next }
        $3 != "active" { next }
        {
            avail=$(NF-1); total=$4
            div = kib ? 1048576 : 1073741824
            printf "%s %s %.1f %.1f\n", $1, $2, avail/div, total/div
        }'
}

storage_free_mb() {
    local storage="$1" rows name type avail total
    rows=$(storage_rows)
    while read -r name type avail total; do
        [[ "$name" == "$storage" ]] || continue
        awk -v a="$avail" 'BEGIN { printf "%d\n", a * 1024 }'
        return 0
    done <<< "$rows"
    echo 0
}

select_storage() {
    if [[ -n "$CT_STORAGE" ]]; then
        pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CT_STORAGE" || \
            die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
        return 0
    fi
    header "Storage-Auswahl"
    local rows thin_pick="" other_pick="" name type avail total reserve fits
    rows=$(storage_rows)
    [[ -n "$rows" ]] || die "Keine aktiven rootdir-Storages gefunden (pvesm status prüfen)."
    while read -r name type avail total; do
        case "$type" in
            lvmthin|zfspool|btrfs)
                reserve=$(awk -v t="$total" 'BEGIN { r = t * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
                fits=$(awk -v a="$avail" -v d="$CT_ROOTFS" -v r="$reserve" 'BEGIN { print (a - d >= r) ? 1 : 0 }')
                if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
                    thin_pick="$name"; thin_pick_avail="$avail"
                fi
                ;;
            dir|lvm|cephfs|rbd|nfs|cifs)
                fits=$(awk -v a="$avail" -v d="$CT_ROOTFS" 'BEGIN { print (a >= d) ? 1 : 0 }')
                if [[ "$fits" == "1" && -z "$other_pick" ]]; then
                    other_pick="$name"; other_pick_avail="$avail"
                fi
                ;;
        esac
    done <<< "$rows"
    if [[ -n "$thin_pick" ]]; then
        CT_STORAGE="$thin_pick"
        ok "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
    elif [[ -n "$other_pick" ]]; then
        CT_STORAGE="$other_pick"
        ok "Storage automatisch gewählt: ${CT_STORAGE} (${other_pick_avail} GB frei; Thin-Pool hatte nicht genug Reserve)"
    else
        die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve).
  pvesm status prüfen, aufräumen, kleineres Disk wählen oder STORAGE explizit setzen."
    fi
}

# ── Template ────────────────────────────────────────────────────────────────
select_template() {
    header "Template"
    TPL_STORAGE=$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 && $1=="local" {print $1; exit}' || true)
    [[ -n "$TPL_STORAGE" ]] || TPL_STORAGE=$(pvesm status --content vztmpl 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)
    [[ -n "$TPL_STORAGE" ]] || TPL_STORAGE="local"
    info "Aktualisiere Template-Liste (pveam update)"
    pveam update >/dev/null 2>&1 || true
    local avail ver tpl=""
    avail=$(pveam available --section system 2>/dev/null || true)
    for ver in 13 12; do
        tpl=$(printf '%s\n' "$avail" | awk -v v="$ver" '$2 ~ ("^debian-" v "-standard_.*_amd64\\.tar\\.[a-z]+$") {print $2}' | sort -V | tail -n1 || true)
        [[ -n "$tpl" ]] && break
    done
    [[ -n "$tpl" ]] || die "Kein passendes Debian-Template (13 oder 12, amd64) verfügbar."
    info "Lade Template ${tpl} nach ${TPL_STORAGE}"
    pveam download "$TPL_STORAGE" "$tpl" >/dev/null 2>&1 || true
    TEMPLATE_VOLID=$(pveam list "$TPL_STORAGE" 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
    [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde in '${TPL_STORAGE}' nicht gefunden.
  Debug: pveam list ${TPL_STORAGE} | grep -F ${tpl}"
    ok "Template: ${TEMPLATE_VOLID}"
}

# ── Container ───────────────────────────────────────────────────────────────
verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    state="${state#status: }"
    if [[ "$state" == "running" ]]; then
        ok "Container ${id} läuft"
        return 0
    fi
    warn "Container ${id} läuft nicht (Status: ${state:-unbekannt}) – starte manuell …"
    out=$(pct start "$id" 2>&1 || true)
    if pct status "$id" 2>/dev/null | grep -q running; then
        ok "Container ${id} läuft nach pct start"
        return 0
    fi
    die "Container ${id} startet nicht. pct start sagte: ${out:-<keine Ausgabe>}"
}

create_container() {
    header "Container ${CT_ID}"
    local net="name=eth0,bridge=${CT_BRIDGE}"
    if [[ "$CT_IP" == "dhcp" ]]; then
        net+=",ip=dhcp"
    else
        net+=",ip=${CT_IP}"
        [[ -n "$CT_GATEWAY" ]] && net+=",gw=${CT_GATEWAY}"
    fi
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -hex 8)
    local -a args=(
        "$CT_ID" "$TEMPLATE_VOLID"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
        --net0 "$net"
        --unprivileged "$UNPRIV"
        --features "nesting=1,keyctl=1"
        --onboot 1
        --start 1
        --password "$CT_PASSWORD"
        --description "${APP_NAME} – ${UPSTREAM_OWNER}/${UPSTREAM_REPO} (${UPSTREAM_LICENSE}), SvaStudioServer Installer v${INSTALLER_VERSION}"
    )
    info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk, ${CT_STORAGE}, ${net}"
    pct create "${args[@]}"
    verify_ct_started "$CT_ID"
}

get_ct_ip() {
    local id="$1"
    if [[ "$CT_IP" != "dhcp" && -n "$CT_IP" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

wait_for_container() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container …"
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) …"
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        [[ $tries -ge 10 ]] && break
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    [[ -n "$host_ns" ]] && ns_list="$host_ns $ns_list"
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list)"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf" || true
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns' || true
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback)."
}

ensure_ct_running() {
    local id="$1" state i ip=""
    state=$(pct status "$id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $id läuft nicht (Status: ${state}) – starte ihn …"
    pct start "$id" 2>&1 | tail -2 || true
    for i in $(seq 1 60); do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $id hat nach 60 s keine IP (Bridge/Netz prüfen)."
}

load_ct_config() {
    local cfg c m r storage size
    cfg=$(pct config "$CT_ID" 2>/dev/null || true)
    c=$(printf '%s\n' "$cfg" | awk -F': ' '/^cores:/{print $2; exit}' || true)
    m=$(printf '%s\n' "$cfg" | awk -F': ' '/^memory:/{print $2; exit}' || true)
    r=$(printf '%s\n' "$cfg" | awk -F': ' '/^rootfs:/{print $2; exit}' || true)
    [[ -n "$c" ]] && CT_CORES="$c"
    [[ -n "$m" ]] && CT_MEMORY="$m"
    if [[ -n "$r" ]]; then
        storage="${r%%:*}"
        [[ -n "$storage" ]] && CT_STORAGE="$storage"
        size="${r##*size=}"
        if [[ "$size" =~ ^([0-9]+)G$ ]]; then
            CT_ROOTFS="${BASH_REMATCH[1]}"
        fi
    fi
    return 0
}

# ── Basis & Docker im CT ────────────────────────────────────────────────────
# shellcheck disable=SC2016
setup_base_in_ct() {
    header "Basis & Docker im Container"
    info "Installiere ca-certificates, curl, gnupg, openssl, jq, git, zip und Docker CE + Compose-Plugin …"
    pct exec "$CT_ID" -- bash -c '
        set -Eeuo pipefail
        export DEBIAN_FRONTEND=noninteractive
        LOG=/var/log/sva-studio-setup.log
        : > "$LOG"
        exec >>"$LOG" 2>&1
        timedatectl set-timezone Europe/Berlin 2>/dev/null || true
        apt-get update -qq
        apt-get install -y -qq ca-certificates curl gnupg openssl jq git zip
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL --retry 3 --max-time 30 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
        # shellcheck disable=SC1091
        . /etc/os-release
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
        apt-get update -qq
        apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
        systemctl enable --now docker
        echo "DOCKER_INSTALL_OK"
    ' || {
        err "Docker-Installation im Container fehlgeschlagen."
        pct exec "$CT_ID" -- tail -n 40 /var/log/sva-studio-setup.log 2>/dev/null | sed 's/^/    /' || true
        return 1
    }
    ok "Docker + Compose-Plugin installiert"
    local ver
    ver=$(pct exec "$CT_ID" -- docker compose version --short 2>/dev/null | tr -d 'v[:space:]' || true)
    [[ -n "$ver" ]] || die "docker compose (v2-Plugin) fehlt im Container."
    ok "Docker Compose ${ver}"
    verify_ct_dns "$CT_ID"
}

# ── Upstream-Release & Image-Tag ────────────────────────────────────────────
resolve_release_tag() {
    local want="${1:-}" tag=""
    if [[ -n "$want" ]]; then
        echo "$want"
        return 0
    fi
    tag=$(curl -fsSL --max-time 20 "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | jq -r '.tag_name // empty' 2>/dev/null || true)
    if [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        tag=$(curl -fsSL --max-time 20 -o /dev/null -w '%{url_effective}' \
            "https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null || true)
        tag="${tag##*/}"
    fi
    if [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        tag="$FALLBACK_RELEASE_TAG"
    fi
    echo "$tag"
}

resolve_image_tag() {
    # GHCR-Image-Tag = Commit-SHA des Release-Tags; Fallback: latest
    local tag="$1" sha="" token code
    sha=$(git ls-remote "https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git" "refs/tags/${tag}^{}" 2>/dev/null | awk '{print $1}' | head -n1 || true)
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || sha=""
    if [[ -n "$sha" ]]; then
        token=$(curl -fsSL --max-time 20 "https://ghcr.io/token?scope=repository:${UPSTREAM_OWNER}/${UPSTREAM_REPO}:pull" 2>/dev/null | jq -r '.token // empty' || true)
        if [[ -n "$token" ]]; then
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
                -H "Authorization: Bearer ${token}" \
                -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' \
                "https://ghcr.io/v2/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/manifests/${sha}" || true)
            if [[ "$code" == "200" ]]; then
                echo "$sha"
                return 0
            fi
        fi
    fi
    echo "latest"
}

install_upstream_theme() {
    header "Upstream-Theme (Keycloak sva-kern2)"
    local tag="$1"
    local theme_dir="${APP_DIR}/keycloak-themes"
    local jar="${theme_dir}/sva-kern2.jar"
    local ok_theme=0
    pct exec "$CT_ID" -- bash -c "
        set -Eeuo pipefail
        mkdir -p '${theme_dir}'
        rm -rf '${UPSTREAM_DIR}'
        git clone --depth 1 --filter=blob:none --no-checkout --branch '${tag}' 'https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git' '${UPSTREAM_DIR}' >/dev/null 2>&1
        git -C '${UPSTREAM_DIR}' sparse-checkout init --cone >/dev/null 2>&1 || true
        git -C '${UPSTREAM_DIR}' sparse-checkout set deploy/keycloak/themes/sva-kern2 >/dev/null 2>&1
        git -C '${UPSTREAM_DIR}' checkout '${tag}' >/dev/null 2>&1
        test -f '${UPSTREAM_DIR}/deploy/keycloak/themes/sva-kern2/META-INF/keycloak-themes.json'
    " 2>/dev/null || ok_theme=1
    if (( ok_theme == 0 )); then
        pct exec "$CT_ID" -- bash -c "
            set -Eeuo pipefail
            rm -f '${jar}'
            cd '${UPSTREAM_DIR}/deploy/keycloak/themes/sva-kern2'
            zip -qr '${jar}' .
            test -s '${jar}'
        " || ok_theme=1
    fi
    if (( ok_theme != 0 )); then
        warn "Sparse-Clone fehlgeschlagen – lade Theme-Tarball als Fallback …"
        pct exec "$CT_ID" -- bash -c "
            set -Eeuo pipefail
            tmp=\$(mktemp -d)
            curl -fsSL --retry 3 --max-time 120 'https://codeload.github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/tar.gz/refs/tags/${tag}' -o \"\$tmp/repo.tgz\"
            tar -xzf \"\$tmp/repo.tgz\" -C \"\$tmp\" --wildcards '*/deploy/keycloak/themes/sva-kern2/*'
            src=\$(find \"\$tmp\" -type d -path '*/deploy/keycloak/themes/sva-kern2' | head -n1)
            test -n \"\$src\"
            rm -f '${jar}'
            (cd \"\$src\" && zip -qr '${jar}' .)
            rm -rf \"\$tmp\"
            test -s '${jar}'
        " || { warn "Theme-JAR konnte nicht erstellt werden – Keycloak nutzt Standard-Theme."; return 0; }
    fi
    ok "Keycloak-Theme-JAR bereit: ${jar}"
}

# ── Secrets ─────────────────────────────────────────────────────────────────
generate_secrets() {
    POSTGRES_PASSWORD=$(openssl rand -hex 24)
    KC_DB_PASSWORD=$(openssl rand -hex 24)
    if [[ -z "$KEYCLOAK_ADMIN_PASSWORD" ]]; then
        KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 12)
    fi
    APP_DB_PASSWORD=$(openssl rand -hex 24)
    STUDIO_JOB_WORKER_DB_PASSWORD=$(openssl rand -hex 24)
    WASTE_DATABASE_PROVISIONER_PASSWORD=$(openssl rand -hex 24)
    REDIS_PASSWORD=$(openssl rand -hex 24)
    REDIS_SNAPSHOT_HMAC_SECRET=$(openssl rand -hex 32)
    ENCRYPTION_KEY=$(openssl rand -base64 32 | tr -d '\n')
    IAM_PII_KEYRING_JSON="{\"k1\":\"$(openssl rand -base64 32 | tr -d '\n')\"}"
    SVA_AUTH_CLIENT_SECRET=$(openssl rand -hex 24)
    SVA_AUTH_STATE_SECRET=$(openssl rand -hex 32)
    KEYCLOAK_ADMIN_CLIENT_SECRET=$(openssl rand -hex 24)
    KEYCLOAK_PROVISIONER_CLIENT_SECRET=$(openssl rand -hex 24)
    if [[ -z "$STUDIO_ADMIN_PASSWORD" ]]; then
        STUDIO_ADMIN_PASSWORD=$(openssl rand -hex 12)
    fi
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(openssl rand -hex 8)
    return 0
}

load_existing_env() {
    ENV_CONTENT=$(pct exec "$CT_ID" -- cat "${APP_DIR}/.env" 2>/dev/null || true)
    [[ -n "$ENV_CONTENT" ]] || return 1
    local v
    v=$(env_val POSTGRES_PASSWORD); [[ -n "$v" ]] && POSTGRES_PASSWORD="$v"
    v=$(env_val POSTGRES_USER); [[ -n "$v" ]] && POSTGRES_USER="$v"
    v=$(env_val POSTGRES_DB); [[ -n "$v" ]] && POSTGRES_DB="$v"
    v=$(env_val KC_DB_USER); [[ -n "$v" ]] && KC_DB_USER="$v"
    v=$(env_val KC_DB_PASSWORD); [[ -n "$v" ]] && KC_DB_PASSWORD="$v"
    v=$(env_val KEYCLOAK_ADMIN_USERNAME); [[ -n "$v" ]] && KEYCLOAK_ADMIN_USERNAME="$v"
    v=$(env_val KEYCLOAK_ADMIN_PASSWORD); [[ -n "$v" ]] && KEYCLOAK_ADMIN_PASSWORD="$v"
    v=$(env_val APP_DB_USER); [[ -n "$v" ]] && APP_DB_USER="$v"
    v=$(env_val APP_DB_PASSWORD); [[ -n "$v" ]] && APP_DB_PASSWORD="$v"
    v=$(env_val STUDIO_JOB_WORKER_DB_USER); [[ -n "$v" ]] && STUDIO_JOB_WORKER_DB_USER="$v"
    v=$(env_val STUDIO_JOB_WORKER_DB_PASSWORD); [[ -n "$v" ]] && STUDIO_JOB_WORKER_DB_PASSWORD="$v"
    v=$(env_val WASTE_DATABASE_PROVISIONER_USER); [[ -n "$v" ]] && WASTE_DATABASE_PROVISIONER_USER="$v"
    v=$(env_val WASTE_DATABASE_PROVISIONER_PASSWORD); [[ -n "$v" ]] && WASTE_DATABASE_PROVISIONER_PASSWORD="$v"
    v=$(env_val REDIS_PASSWORD); [[ -n "$v" ]] && REDIS_PASSWORD="$v"
    v=$(env_val REDIS_SNAPSHOT_HMAC_SECRET); [[ -n "$v" ]] && REDIS_SNAPSHOT_HMAC_SECRET="$v"
    v=$(env_val ENCRYPTION_KEY); [[ -n "$v" ]] && ENCRYPTION_KEY="$v"
    v=$(env_val IAM_PII_KEYRING_JSON); [[ -n "$v" ]] && IAM_PII_KEYRING_JSON="$v"
    v=$(env_val SVA_AUTH_CLIENT_SECRET); [[ -n "$v" ]] && SVA_AUTH_CLIENT_SECRET="$v"
    v=$(env_val SVA_AUTH_STATE_SECRET); [[ -n "$v" ]] && SVA_AUTH_STATE_SECRET="$v"
    v=$(env_val KEYCLOAK_ADMIN_CLIENT_SECRET); [[ -n "$v" ]] && KEYCLOAK_ADMIN_CLIENT_SECRET="$v"
    v=$(env_val KEYCLOAK_PROVISIONER_CLIENT_SECRET); [[ -n "$v" ]] && KEYCLOAK_PROVISIONER_CLIENT_SECRET="$v"
    v=$(env_val STUDIO_ADMIN_USERNAME); [[ -n "$v" ]] && STUDIO_ADMIN_USERNAME="$v"
    v=$(env_val STUDIO_ADMIN_EMAIL); [[ -n "$v" ]] && STUDIO_ADMIN_EMAIL="$v"
    v=$(env_val STUDIO_ADMIN_PASSWORD); [[ -n "$v" ]] && STUDIO_ADMIN_PASSWORD="$v"
    v=$(env_val APP_PORT); [[ -n "$v" ]] && APP_PORT="$v"
    v=$(env_val KEYCLOAK_PORT); [[ -n "$v" ]] && KEYCLOAK_PORT="$v"
    # Upgrade alter Installationen: Keycloak lief anfangs auf HTTP 8080; openid-client v6 verlangt HTTPS.
    [[ "$KEYCLOAK_PORT" == "8080" ]] && KEYCLOAK_PORT="8443"
    v=$(env_val SVA_INSTANCE_ID); [[ -n "$v" ]] && INSTANCE_ID="$v"
    v=$(env_val SVA_PARENT_DOMAIN); [[ -n "$v" ]] && TENANT_PARENT_DOMAIN="$v"
    return 0
}

env_val() {
    printf '%s\n' "$ENV_CONTENT" | sed -n "s/^$1=//p" | head -n1
}

ensure_secrets() {
    [[ -n "$POSTGRES_PASSWORD" ]] || POSTGRES_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$KC_DB_PASSWORD" ]] || KC_DB_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$KEYCLOAK_ADMIN_PASSWORD" ]] || KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 12)
    [[ -n "$APP_DB_PASSWORD" ]] || APP_DB_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$STUDIO_JOB_WORKER_DB_PASSWORD" ]] || STUDIO_JOB_WORKER_DB_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$WASTE_DATABASE_PROVISIONER_PASSWORD" ]] || WASTE_DATABASE_PROVISIONER_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$REDIS_PASSWORD" ]] || REDIS_PASSWORD=$(openssl rand -hex 24)
    [[ -n "$REDIS_SNAPSHOT_HMAC_SECRET" ]] || REDIS_SNAPSHOT_HMAC_SECRET=$(openssl rand -hex 32)
    [[ -n "$ENCRYPTION_KEY" ]] || ENCRYPTION_KEY=$(openssl rand -base64 32 | tr -d '\n')
    [[ -n "$IAM_PII_KEYRING_JSON" ]] || IAM_PII_KEYRING_JSON="{\"k1\":\"$(openssl rand -base64 32 | tr -d '\n')\"}"
    [[ -n "$SVA_AUTH_CLIENT_SECRET" ]] || SVA_AUTH_CLIENT_SECRET=$(openssl rand -hex 24)
    [[ -n "$SVA_AUTH_STATE_SECRET" ]] || SVA_AUTH_STATE_SECRET=$(openssl rand -hex 32)
    [[ -n "$KEYCLOAK_ADMIN_CLIENT_SECRET" ]] || KEYCLOAK_ADMIN_CLIENT_SECRET=$(openssl rand -hex 24)
    [[ -n "$KEYCLOAK_PROVISIONER_CLIENT_SECRET" ]] || KEYCLOAK_PROVISIONER_CLIENT_SECRET=$(openssl rand -hex 24)
    [[ -n "$STUDIO_ADMIN_PASSWORD" ]] || STUDIO_ADMIN_PASSWORD=$(openssl rand -hex 12)
    return 0
}

compute_public_urls() {
    [[ -n "$CT_IP_RESOLVED" ]] || die "Container-IP unbekannt – URLs können nicht berechnet werden."
    ROOT_HOST="$CT_IP_RESOLVED"
    PUBLIC_BASE_URL="https://${CT_IP_RESOLVED}"
    KEYCLOAK_PUBLIC_URL="https://${CT_IP_RESOLVED}:${KEYCLOAK_PORT}"
}

# ── Dateien & Konfiguration schreiben ───────────────────────────────────────
write_env_content() {
    local dst="$1"
    cat > "$dst" <<EOF
# SVA Studio – Umgebung (generiert von SvaStudioServer-Installer v${INSTALLER_VERSION})
# Rechte: 0600. Enthält Secrets – nicht teilen.
SVA_IMAGE_TAG=${RESOLVED_IMAGE_TAG}
SVA_RELEASE_TAG=${RESOLVED_TAG}
SVA_DEPLOYMENT_ENVIRONMENT=production
SVA_DEPLOY_REVISION=${RESOLVED_TAG}
SVA_RUNTIME_PROFILE=studio
KEYCLOAK_IMAGE_TAG=${KEYCLOAK_IMAGE_TAG}
APP_PORT=${APP_PORT}
KEYCLOAK_PORT=${KEYCLOAK_PORT}
POSTGRES_DB=${POSTGRES_DB}
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
KC_DB_USER=${KC_DB_USER}
KC_DB_PASSWORD=${KC_DB_PASSWORD}
KEYCLOAK_ADMIN_USERNAME=${KEYCLOAK_ADMIN_USERNAME}
KEYCLOAK_ADMIN_PASSWORD=${KEYCLOAK_ADMIN_PASSWORD}
APP_DB_USER=${APP_DB_USER}
APP_DB_PASSWORD=${APP_DB_PASSWORD}
STUDIO_JOB_WORKER_DB_USER=${STUDIO_JOB_WORKER_DB_USER}
STUDIO_JOB_WORKER_DB_PASSWORD=${STUDIO_JOB_WORKER_DB_PASSWORD}
WASTE_DATABASE_PROVISIONER_USER=${WASTE_DATABASE_PROVISIONER_USER}
WASTE_DATABASE_PROVISIONER_PASSWORD=${WASTE_DATABASE_PROVISIONER_PASSWORD}
REDIS_PASSWORD=${REDIS_PASSWORD}
REDIS_SNAPSHOT_HMAC_SECRET=${REDIS_SNAPSHOT_HMAC_SECRET}
ENCRYPTION_KEY=${ENCRYPTION_KEY}
IAM_PII_ACTIVE_KEY_ID=k1
IAM_PII_KEYRING_JSON=${IAM_PII_KEYRING_JSON}
SVA_AUTH_CLIENT_ID=sva-studio
SVA_AUTH_CLIENT_SECRET=${SVA_AUTH_CLIENT_SECRET}
SVA_AUTH_STATE_SECRET=${SVA_AUTH_STATE_SECRET}
KEYCLOAK_ADMIN_CLIENT_ID=sva-studio-iam-service
KEYCLOAK_ADMIN_CLIENT_SECRET=${KEYCLOAK_ADMIN_CLIENT_SECRET}
KEYCLOAK_ADMIN_BASE_URL=${KEYCLOAK_PUBLIC_URL}
KEYCLOAK_ADMIN_REALM=sva-studio
KEYCLOAK_PROVISIONER_BASE_URL=${KEYCLOAK_PUBLIC_URL}
KEYCLOAK_PROVISIONER_REALM=master
KEYCLOAK_PROVISIONER_CLIENT_ID=sva-studio-provisioner
KEYCLOAK_PROVISIONER_CLIENT_SECRET=${KEYCLOAK_PROVISIONER_CLIENT_SECRET}
KEYCLOAK_PUBLIC_URL=${KEYCLOAK_PUBLIC_URL}
SVA_PUBLIC_BASE_URL=${PUBLIC_BASE_URL}
SVA_HOST_IP=${CT_IP_RESOLVED}
SVA_PUBLIC_HOST=${ROOT_HOST}
SVA_PARENT_DOMAIN=${TENANT_PARENT_DOMAIN}
SVA_STUDIO_ROOT_HOST=${ROOT_HOST}
SVA_ALLOWED_INSTANCE_IDS=${INSTANCE_ID}
SVA_INSTANCE_ID=${INSTANCE_ID}
SVA_AUTH_ISSUER=${KEYCLOAK_PUBLIC_URL}/realms/sva-studio
SVA_AUTH_REDIRECT_URI=${PUBLIC_BASE_URL}/auth/callback
SVA_AUTH_POST_LOGOUT_REDIRECT_URI=${PUBLIC_BASE_URL}/
IAM_CSRF_ALLOWED_ORIGINS=${PUBLIC_BASE_URL}
SVA_DOCUMENTATION_BASE_URL=https://smart-village-solutions.github.io/sva-studio-user-documentation/
SVA_MANAGED_MAPSTICK_URL=
SVA_STUDIO_BRANDING=sva-studio
STUDIO_ADMIN_USERNAME=${STUDIO_ADMIN_USERNAME}
STUDIO_ADMIN_EMAIL=${STUDIO_ADMIN_EMAIL}
STUDIO_ADMIN_PASSWORD=${STUDIO_ADMIN_PASSWORD}
EOF
    chmod 600 "$dst"
}

write_compose_file() {
    local dst="$1"
    cat > "$dst" <<'EOF'
# SVA Studio – Standalone-Compose-Stack (generiert von SvaStudioServer-Installer).
# Images: offizielles GHCR-Image + Postgres 16 + Redis 7 + Keycloak.
name: sva-studio

x-sva-image: &sva-image ghcr.io/smart-village-solutions/sva-studio:${SVA_IMAGE_TAG:?SVA_IMAGE_TAG fehlt in .env}

services:
  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    # Kleine Single-Node-Installation: reduziert Commit-Latenz (Keycloak-Realm-Anlage
    # muss unter dem 5-s-Connect-Timeout des Upstream-Keycloak-Clients bleiben).
    command: ["postgres", "-c", "synchronous_commit=off"]
    environment:
      POSTGRES_DB: ${POSTGRES_DB:-sva_studio}
      POSTGRES_USER: ${POSTGRES_USER:-sva}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD fehlt in .env}
    volumes:
      - postgres-data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $${POSTGRES_USER} -d $${POSTGRES_DB}"]
      interval: 5s
      timeout: 3s
      retries: 30

  redis:
    image: redis:7-alpine
    restart: unless-stopped
    environment:
      REDIS_PASSWORD: ${REDIS_PASSWORD:?REDIS_PASSWORD fehlt in .env}
    command:
      - sh
      - -ec
      - |
        exec redis-server --appendonly yes --maxmemory 256mb --maxmemory-policy allkeys-lru --requirepass "$${REDIS_PASSWORD}"
    volumes:
      - redis-data:/data
    healthcheck:
      test: ["CMD-SHELL", "REDISCLI_AUTH=$${REDIS_PASSWORD} redis-cli ping | grep -q PONG"]
      interval: 5s
      timeout: 3s
      retries: 30

  keycloak:
    image: quay.io/keycloak/keycloak:${KEYCLOAK_IMAGE_TAG:-26.7.2}
    restart: unless-stopped
    command: ["start", "--http-enabled=true", "--hostname-strict=false", "--cache=local", "--health-enabled=true", "--https-port=8443", "--https-certificate-file=/etc/sva-studio/tls/server.crt", "--https-certificate-key-file=/etc/sva-studio/tls/server.key"]
    environment:
      KC_DB: postgres
      KC_DB_URL: jdbc:postgresql://postgres:5432/keycloak
      KC_DB_USERNAME: ${KC_DB_USER:-keycloak}
      KC_DB_PASSWORD: ${KC_DB_PASSWORD:?KC_DB_PASSWORD fehlt in .env}
      KC_BOOTSTRAP_ADMIN_USERNAME: ${KEYCLOAK_ADMIN_USERNAME:-admin}
      KC_BOOTSTRAP_ADMIN_PASSWORD: ${KEYCLOAK_ADMIN_PASSWORD:?KEYCLOAK_ADMIN_PASSWORD fehlt in .env}
      KC_HTTP_ENABLED: "true"
      KC_HOSTNAME_STRICT: "false"
      KC_HEALTH_ENABLED: "true"
      KC_HOSTNAME: ${KEYCLOAK_PUBLIC_URL:?KEYCLOAK_PUBLIC_URL fehlt in .env}
    ports:
      - "${KEYCLOAK_PORT:-8443}:8443"
    volumes:
      - ./keycloak-themes/sva-kern2.jar:/opt/keycloak/providers/sva-kern2.jar:ro
      - ./tls:/etc/sva-studio/tls:ro
    depends_on:
      postgres:
        condition: service_healthy
    healthcheck:
      test: ["CMD-SHELL", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /realms/master/.well-known/openid-configuration HTTP/1.0\\r\\nHost: localhost\\r\\n\\r\\n' >&3 && head -1 <&3 | grep -q '200'"]
      interval: 10s
      timeout: 5s
      retries: 30
      start_period: 30s

  migrate:
    image: *sva-image
    profiles: ["jobs"]
    entrypoint: ["./migrate-entrypoint.sh"]
    restart: "no"
    env_file: .env
    environment:
      NODE_ENV: production
      SVA_RUNTIME_PROFILE: studio
      POSTGRES_HOST: postgres
      POSTGRES_PORT: "5432"
      WASTE_TENANT_MIGRATIONS_ENABLED: "false"
      SSF_PLUGIN_DATABASE_ENABLED: "false"
    depends_on:
      postgres:
        condition: service_healthy

  bootstrap:
    image: *sva-image
    profiles: ["jobs"]
    entrypoint: ["./bootstrap-entrypoint.sh"]
    restart: "no"
    env_file: .env
    environment:
      NODE_ENV: production
      SVA_RUNTIME_PROFILE: studio
      POSTGRES_HOST: postgres
      POSTGRES_PORT: "5432"
    depends_on:
      postgres:
        condition: service_healthy

  app:
    image: *sva-image
    restart: unless-stopped
    env_file: .env
    environment:
      NODE_ENV: production
      HOST: 0.0.0.0
      PORT: "3000"
      SVA_RUNTIME_PROFILE: studio
      SVA_PLUGIN_OPERATION_WORKER_ENABLED: "true"
      SVA_PLUGIN_OPERATION_WORKER_LANE: default
      ENABLE_OTEL: "false"
      SVA_ENABLE_SERVER_CONSOLE_LOGS: "true"
      SVA_INSTANCE_PROVISIONER_INTERNAL_BASE_URL: http://provisioner:3000
      MEDIA_SCAN_ENABLED: "false"
      SVA_STUDIO_MCP_ENABLED: "false"
      SVA_TRUST_FORWARDED_HEADERS: "true"
      SVA_STUDIO_BRANDING: sva-studio
      IAM_UI_ENABLED: "true"
      IAM_ADMIN_ENABLED: "true"
      IAM_BULK_ENABLED: "true"
      VITE_IAM_UI_ENABLED: "true"
      VITE_IAM_ADMIN_ENABLED: "true"
      VITE_IAM_BULK_ENABLED: "true"
      IAM_ROLE_RECONCILE_INTERVAL_MS: "300000"
      IAM_ROLE_RECONCILE_INSTANCE_IDS: ""
      SVA_MAINSERVER_SCOPE_RESOLVER_MODE: shadow
      SVA_AUTH_DEBUG_HEADERS: "false"
      NODE_EXTRA_CA_CERTS: /etc/sva-studio/tls/ca.crt
    volumes:
      - ./tls:/etc/sva-studio/tls:ro
    ports:
      - "127.0.0.1:${APP_PORT:-3000}:3000"
    extra_hosts:
      - "${SVA_INSTANCE_ID:-demo}.${SVA_PARENT_DOMAIN:-sva.local}:${SVA_HOST_IP:-127.0.0.1}"
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
      keycloak:
        condition: service_started
    healthcheck:
      test: ["CMD-SHELL", "node -e \"fetch('http://127.0.0.1:3000/health/live').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))\""]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 30s

  provisioner:
    image: *sva-image
    entrypoint: ["./provisioner-entrypoint.sh"]
    restart: unless-stopped
    env_file: .env
    environment:
      NODE_ENV: production
      HOST: 0.0.0.0
      PORT: "3000"
      SVA_RUNTIME_PROFILE: studio
      SVA_INSTANCE_PROVISIONER_LOCAL_HANDLING: "true"
      SVA_TRUST_FORWARDED_HEADERS: "true"
      SVA_PROVISIONER_COMBINED_WORKER: "true"
      SVA_PLUGIN_OPERATION_WORKER_ENABLED: "true"
      SVA_PLUGIN_OPERATION_WORKER_LANE: privileged
      SVA_PLUGIN_OPERATION_WORKER_CONCURRENCY: "1"
      SVA_KEYCLOAK_PROVISIONER_POLL_INTERVAL_MS: "5000"
      ENABLE_OTEL: "false"
      SVA_ENABLE_SERVER_CONSOLE_LOGS: "true"
      SVA_STUDIO_MCP_ENABLED: "false"
      MEDIA_SCAN_ENABLED: "false"
      IAM_UI_ENABLED: "true"
      IAM_ADMIN_ENABLED: "true"
      IAM_BULK_ENABLED: "true"
      WASTE_DATABASE_PROVISIONER_USER: ${WASTE_DATABASE_PROVISIONER_USER:-sva_waste_provisioner}
      WASTE_DATABASE_PROVISIONER_PASSWORD_FILE: /run/secrets/waste_database_provisioner_password
      WASTE_DATABASE_PROVISIONER_HOST: postgres
      WASTE_DATABASE_PROVISIONER_PORT: "5432"
      WASTE_DATABASE_PROVISIONER_DATABASE: ${POSTGRES_DB:-sva_studio}
      NODE_EXTRA_CA_CERTS: /etc/sva-studio/tls/ca.crt
    volumes:
      - ./tls:/etc/sva-studio/tls:ro
    extra_hosts:
      - "${SVA_INSTANCE_ID:-demo}.${SVA_PARENT_DOMAIN:-sva.local}:${SVA_HOST_IP:-127.0.0.1}"
    secrets:
      - waste_database_provisioner_password
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
      keycloak:
        condition: service_started

  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    ports:
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./tls:/etc/sva-studio/tls:ro
      - caddy-data:/data
      - caddy-config:/config
    depends_on:
      app:
        condition: service_started

volumes:
  postgres-data:
  redis-data:
  caddy-data:
  caddy-config:

secrets:
  waste_database_provisioner_password:
    file: ./secrets/waste_database_provisioner_password
EOF
    chmod 644 "$dst"
}

write_caddyfile() {
    local dst="$1"
    cat > "$dst" <<'EOF'
# SVA Studio – TLS-Terminator (generiert von SvaStudioServer-Installer).
# Selbstsigniertes Zertifikat mit SAN IP + *.parent-domain aus ./tls.
{
	admin off
	auto_https off
}
:443 {
	tls /etc/sva-studio/tls/server.crt /etc/sva-studio/tls/server.key
	reverse_proxy app:3000
	encode zstd gzip
}
EOF
    chmod 644 "$dst"
}

write_ensure_kc_db_sql() {
    local dst="$1"
    cat > "$dst" <<EOF
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', '${KC_DB_USER}', '${KC_DB_PASSWORD}')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${KC_DB_USER}')\gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', '${KC_DB_USER}', '${KC_DB_PASSWORD}')\gexec
SELECT format('CREATE DATABASE %I OWNER %I', 'keycloak', '${KC_DB_USER}')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'keycloak')\gexec
EOF
    chmod 644 "$dst"
}

write_keycloak_bootstrap_script() {
    local dst="$1"
    cat > "$dst" <<EOF
#!/usr/bin/env bash
# Legt Realm, Clients, Service-Accounts und Plattform-Admin in Keycloak an/aktualisiert sie (idempotent).
set -Eeuo pipefail

KC_URL='https://127.0.0.1:${KEYCLOAK_PORT}'
REALM='sva-studio'
PLATFORM_CLIENT_ID='sva-studio'
PLATFORM_CLIENT_SECRET='${SVA_AUTH_CLIENT_SECRET}'
PLATFORM_BASE='${PUBLIC_BASE_URL}'
PLATFORM_REDIRECT='${PUBLIC_BASE_URL}/auth/callback'
PLATFORM_LOGOUT='${PUBLIC_BASE_URL}/'
IAM_CLIENT_ID='sva-studio-iam-service'
IAM_CLIENT_SECRET='${KEYCLOAK_ADMIN_CLIENT_SECRET}'
PROVISIONER_CLIENT_ID='sva-studio-provisioner'
PROVISIONER_CLIENT_SECRET='${KEYCLOAK_PROVISIONER_CLIENT_SECRET}'
ADMIN_USERNAME='${KEYCLOAK_ADMIN_USERNAME}'
ADMIN_PASSWORD='${KEYCLOAK_ADMIN_PASSWORD}'
STUDIO_ADMIN_USERNAME='${STUDIO_ADMIN_USERNAME}'
STUDIO_ADMIN_EMAIL='${STUDIO_ADMIN_EMAIL}'
STUDIO_ADMIN_PASSWORD='${STUDIO_ADMIN_PASSWORD}'
PLATFORM_ROLE='instance_registry_admin'

log() { printf '[keycloak-bootstrap] %s\n' "\$*" >&2; }
TOKEN=''

api() { curl -kfsS -H "Authorization: Bearer \${TOKEN}" -H 'Content-Type: application/json' "\$@"; }
api_code() { curl -ksS -o /tmp/kc-bootstrap-out.json -w '%{http_code}' -H "Authorization: Bearer \${TOKEN}" "\$@"; }

for _ in \$(seq 1 120); do
  TOKEN=\$(curl -ksS -X POST "\${KC_URL}/realms/master/protocol/openid-connect/token" \\
      -H 'Content-Type: application/x-www-form-urlencoded' \\
      --data-urlencode 'grant_type=password' \\
      --data-urlencode 'client_id=admin-cli' \\
      --data-urlencode "username=\${ADMIN_USERNAME}" \\
      --data-urlencode "password=\${ADMIN_PASSWORD}" 2>/dev/null \\
      | jq -r '.access_token // empty' 2>/dev/null || true)
  [[ -n "\${TOKEN}" ]] && break
  sleep 2
done
[[ -n "\${TOKEN}" ]] || { echo 'Keycloak-Admin-Token nicht erhalten' >&2; exit 1; }
log 'Admin-Token erhalten'

ensure_realm() {
  local realm="\$1" code cur upd
  code=\$(api_code "\${KC_URL}/admin/realms/\${realm}") || true
  if [[ "\$code" == '404' ]]; then
    api -X POST "\${KC_URL}/admin/realms" -d "\$(jq -n --arg r "\$realm" '{realm:\$r,enabled:true,sslRequired:"none",registrationAllowed:false,loginWithEmailAllowed:true,duplicateEmailsAllowed:false,resetPasswordAllowed:true,editUsernameAllowed:false}')" >/dev/null
    log "Realm \$realm angelegt"
  else
    cur=\$(api "\${KC_URL}/admin/realms/\${realm}")
    upd=\$(printf '%s' "\$cur" | jq '.enabled=true | .sslRequired="none"')
    api -X PUT "\${KC_URL}/admin/realms/\${realm}" -d "\$upd" >/dev/null
    log "Realm \$realm vorhanden"
  fi
}

ensure_client() { # realm client_id secret extra_json -> prints uuid
  local realm="\$1" client_id="\$2" secret="\$3" extra="\$4" list id desired merged
  list=\$(api "\${KC_URL}/admin/realms/\${realm}/clients?clientId=\${client_id}")
  id=\$(printf '%s' "\$list" | jq -r '.[0].id // empty')
  desired=\$(jq -n --arg cid "\$client_id" --arg secret "\$secret" --argjson extra "\$extra" \\
    '{clientId:\$cid,enabled:true,protocol:"openid-connect",publicClient:false,secret:\$secret,standardFlowEnabled:true,directAccessGrantsEnabled:false} + \$extra')
  if [[ -z "\$id" ]]; then
    api -X POST "\${KC_URL}/admin/realms/\${realm}/clients" -d "\$desired" >/dev/null
    list=\$(api "\${KC_URL}/admin/realms/\${realm}/clients?clientId=\${client_id}")
    id=\$(printf '%s' "\$list" | jq -r '.[0].id // empty')
    log "Client \${client_id} in \${realm} angelegt"
  else
    merged=\$(printf '%s' "\$list" | jq --argjson d "\$desired" '.[0] + \$d')
    api -X PUT "\${KC_URL}/admin/realms/\${realm}/clients/\${id}" -d "\$merged" >/dev/null
    log "Client \${client_id} in \${realm} aktualisiert"
  fi
  [[ -n "\$id" ]] || { echo "Client \${client_id} konnte nicht ermittelt werden" >&2; exit 1; }
  printf '%s' "\$id"
}

ensure_service_account_roles() { # realm client_id target_client_id roles_json
  local realm="\$1" client_id="\$2" target_client="\$3" role_names="\$4"
  local cid sa_id target_id wanted_json
  cid=\$(api "\${KC_URL}/admin/realms/\${realm}/clients?clientId=\${client_id}" | jq -r '.[0].id // empty')
  [[ -n "\$cid" ]] || { echo "Client \${client_id} fehlt in \${realm}" >&2; exit 1; }
  sa_id=\$(api "\${KC_URL}/admin/realms/\${realm}/clients/\${cid}/service-account-user" | jq -r '.id // empty')
  target_id=\$(api "\${KC_URL}/admin/realms/\${realm}/clients?clientId=\${target_client}" | jq -r '.[0].id // empty')
  if [[ -z "\$sa_id" || -z "\$target_id" ]]; then
    echo "Service-Account/Target fehlt (\${client_id}/\${target_client}) in \${realm}" >&2
    exit 1
  fi
  wanted_json=\$(api "\${KC_URL}/admin/realms/\${realm}/clients/\${target_id}/roles" \\
    | jq --argjson names "\$role_names" '[.[] | select(.name as \$n | (\$names | index(\$n)) != null)]')
  api -X POST "\${KC_URL}/admin/realms/\${realm}/users/\${sa_id}/role-mappings/clients/\${target_id}" -d "\$wanted_json" >/dev/null
  log "Service-Account \${client_id}: Rollen auf \${target_client} zugewiesen"
}

ensure_realm_role() { # realm role_name
  local realm="\$1" role="\$2" code
  code=\$(api_code "\${KC_URL}/admin/realms/\${realm}/roles/\${role}") || true
  if [[ "\$code" == '404' ]]; then
    api -X POST "\${KC_URL}/admin/realms/\${realm}/roles" -d "\$(jq -n --arg n "\$role" '{name:\$n,description:"SVA Studio Plattformrolle"}')" >/dev/null
    log "Realm-Rolle \${role} in \${realm} angelegt"
  fi
}

assign_user_realm_roles() { # realm user_id role1 role2...
  local realm="\$1" uid="\$2"; shift 2
  local rn role_json
  for rn in "\$@"; do
    role_json=\$(api "\${KC_URL}/admin/realms/\${realm}/roles/\${rn}")
    printf '%s' "\$role_json" | jq -c '[{id: .id, name: .name}]' > /tmp/kc-role-assign.json
    api -X POST "\${KC_URL}/admin/realms/\${realm}/users/\${uid}/role-mappings/realm" -d @/tmp/kc-role-assign.json >/dev/null
  done
  rm -f /tmp/kc-role-assign.json
  log "Benutzer-Rollen in \${realm} zugewiesen: \$*"
}

# ── Plattform-Realm ─────────────────────────────────────────────────────────
ensure_realm "\$REALM"
ensure_realm_role "\$REALM" "\$PLATFORM_ROLE"
ensure_realm_role "\$REALM" 'system_admin'

PLATFORM_EXTRA=\$(jq -n --arg base "\$PLATFORM_BASE" --arg redirect "\$PLATFORM_REDIRECT" --arg logout "\$PLATFORM_LOGOUT" \\
  '{serviceAccountsEnabled:false,rootUrl:\$base,baseUrl:\$base,redirectUris:[\$redirect],webOrigins:[\$base],attributes:{"post.logout.redirect.uris":\$logout}}')
platform_client_uuid=\$(ensure_client "\$REALM" "\$PLATFORM_CLIENT_ID" "\$PLATFORM_CLIENT_SECRET" "\$PLATFORM_EXTRA")
log "Plattform-Client \${PLATFORM_CLIENT_ID} bereit (\${platform_client_uuid})"

SERVICE_EXTRA=\$(jq -n '{serviceAccountsEnabled:true,standardFlowEnabled:false,directAccessGrantsEnabled:false,rootUrl:"",redirectUris:[],webOrigins:[]}')
iam_client_uuid=\$(ensure_client "\$REALM" "\$IAM_CLIENT_ID" "\$IAM_CLIENT_SECRET" "\$SERVICE_EXTRA")
log "IAM-Service-Client \${IAM_CLIENT_ID} bereit (\${iam_client_uuid})"

ensure_service_account_roles "\$REALM" "\$IAM_CLIENT_ID" 'realm-management' '["manage-users","view-users","view-realm","manage-realm","view-clients"]'

# Plattform-Admin
users=\$(api "\${KC_URL}/admin/realms/\${REALM}/users?username=\${STUDIO_ADMIN_USERNAME}&exact=true")
uid=\$(printf '%s' "\$users" | jq -r '.[0].id // empty')
if [[ -z "\$uid" ]]; then
  payload=\$(jq -n --arg u "\$STUDIO_ADMIN_USERNAME" --arg e "\$STUDIO_ADMIN_EMAIL" --arg p "\$STUDIO_ADMIN_PASSWORD" \\
    '{username:\$u,email:\$e,firstName:"Studio",lastName:"Admin",enabled:true,emailVerified:true,credentials:[{type:"password",value:\$p,temporary:false}]}')
  api -X POST "\${KC_URL}/admin/realms/\${REALM}/users" -d "\$payload" >/dev/null
  users=\$(api "\${KC_URL}/admin/realms/\${REALM}/users?username=\${STUDIO_ADMIN_USERNAME}&exact=true")
  uid=\$(printf '%s' "\$users" | jq -r '.[0].id // empty')
  log "Plattform-Admin \${STUDIO_ADMIN_USERNAME} angelegt"
else
  cur=\$(api "\${KC_URL}/admin/realms/\${REALM}/users/\${uid}")
  upd=\$(printf '%s' "\$cur" | jq --arg e "\$STUDIO_ADMIN_EMAIL" '.email=\$e | .enabled=true | .emailVerified=true')
  api -X PUT "\${KC_URL}/admin/realms/\${REALM}/users/\${uid}" -d "\$upd" >/dev/null
  log "Plattform-Admin \${STUDIO_ADMIN_USERNAME} vorhanden"
fi
[[ -n "\$uid" ]] || { echo 'Plattform-Admin konnte nicht ermittelt werden' >&2; exit 1; }
assign_user_realm_roles "\$REALM" "\$uid" "\$PLATFORM_ROLE"

# ── Provisioner im master-Realm ─────────────────────────────────────────────
ensure_realm 'master'
PROV_EXTRA=\$(jq -n '{serviceAccountsEnabled:true,standardFlowEnabled:false,directAccessGrantsEnabled:false,rootUrl:"",redirectUris:[],webOrigins:[]}')
prov_client_uuid=\$(ensure_client 'master' "\$PROVISIONER_CLIENT_ID" "\$PROVISIONER_CLIENT_SECRET" "\$PROV_EXTRA")
log "Provisioner-Client \${PROVISIONER_CLIENT_ID} in master bereit (\${prov_client_uuid})"

prov_sa_id=\$(api "\${KC_URL}/admin/realms/master/clients/\${prov_client_uuid}/service-account-user" | jq -r '.id // empty')
[[ -n "\$prov_sa_id" ]] || { echo 'Provisioner-Service-Account fehlt' >&2; exit 1; }
# Built-in-Clients/Rollen im master sicherstellen und zuweisen
for rn in admin create-realm; do
  if [[ "\$(api_code "\${KC_URL}/admin/realms/master/roles/\${rn}")" != '200' ]]; then
    api -X POST "\${KC_URL}/admin/realms/master/roles" -d "\$(jq -n --arg n "\$rn" '{name:\$n}')" >/dev/null || true
  fi
done
assign_user_realm_roles 'master' "\$prov_sa_id" admin create-realm
ensure_service_account_roles 'master' "\$PROVISIONER_CLIENT_ID" 'master-realm' '["manage-realm","manage-clients","manage-users","view-realm","view-users","view-clients"]'

# ── Warmup ──────────────────────────────────────────────────────────────────
# Die erste Realm-Anlage ist auf kleinen Hosts kalt (>5 s) und läuft in den
# 5-s-Connect-Timeout des Upstream-Provisioners. Ein Wegwerf-Realm wärmt
# JIT/Caches, damit die echte Tenant-Anlage danach zuverlässig schnell ist.
api -X DELETE "\${KC_URL}/admin/realms/_sva_warmup" >/dev/null 2>&1 || true
api -X POST "\${KC_URL}/admin/realms" -d '{"realm":"_sva_warmup","enabled":true}' >/dev/null 2>&1 || true
api -X DELETE "\${KC_URL}/admin/realms/_sva_warmup" >/dev/null 2>&1 || true
log "Keycloak-Warmup abgeschlossen"

log "Keycloak-Setup abgeschlossen: Realm sva-studio + Provisioner (master) bereit"
exit 0
EOF
    chmod 700 "$dst"
}

write_credentials_file() {
    local dst="$1"
    cat > "$dst" <<EOF
# SVA Studio – Zugangsdaten (nur im Container, 0600)
ROOT_UI=${PUBLIC_BASE_URL}
KEYCLOAK_URL=${KEYCLOAK_PUBLIC_URL}
KEYCLOAK_ADMIN_URL=${KEYCLOAK_PUBLIC_URL}/admin
KEYCLOAK_ADMIN_USERNAME=${KEYCLOAK_ADMIN_USERNAME}
KEYCLOAK_ADMIN_PASSWORD=${KEYCLOAK_ADMIN_PASSWORD}
STUDIO_ADMIN_USERNAME=${STUDIO_ADMIN_USERNAME}
STUDIO_ADMIN_PASSWORD=${STUDIO_ADMIN_PASSWORD}
TENANT_HOST=${INSTANCE_ID}.${TENANT_PARENT_DOMAIN}
TENANT_URL=https://${INSTANCE_ID}.${TENANT_PARENT_DOMAIN}
PARENT_DOMAIN=${TENANT_PARENT_DOMAIN}
INSTANCE_ID=${INSTANCE_ID}
HOSTS_ENTRY=${CT_IP_RESOLVED} ${INSTANCE_ID}.${TENANT_PARENT_DOMAIN}
EOF
    chmod 600 "$dst"
}

ensure_tls_in_ct() {
    # Erzeugt lokale CA + Server-Zertifikat (SAN=IP) für Keycloak HTTPS.
    # openid-client v6 verlangt einen HTTPS-Issuer; die CA wird per
    # NODE_EXTRA_CA_CERTS in App und Provisioner bekannt gemacht.
    local tls_out
    tls_out=$(pct exec "$CT_ID" -- bash -c "
        set -Eeuo pipefail
        dir='${APP_DIR}/tls'
        mkdir -p \"\$dir\"
        chmod 755 \"\$dir\"
        marker='${CT_IP_RESOLVED}|${TENANT_PARENT_DOMAIN}'
        if [[ -s \"\$dir/server.crt\" && -s \"\$dir/server.key\" && -s \"\$dir/ca.crt\" && \"\$(cat \"\$dir/.marker\" 2>/dev/null || true)\" == \"\$marker\" ]]; then
            chmod 644 \"\$dir/ca.crt\" \"\$dir/server.crt\" \"\$dir/server.key\"
            echo unchanged
            exit 0
        fi
        cd \"\$dir\"
        openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 -subj '/CN=SVA Studio Local CA' >/dev/null 2>&1
        openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj '/CN=${CT_IP_RESOLVED}' >/dev/null 2>&1
        printf 'subjectAltName=IP:${CT_IP_RESOLVED},DNS:${TENANT_PARENT_DOMAIN},DNS:*.${TENANT_PARENT_DOMAIN}\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' > ext.cnf
        openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 3650 -extfile ext.cnf >/dev/null 2>&1
        rm -f ca.key ca.srl server.csr ext.cnf .ip
        printf '%s\n' \"\$marker\" > .marker
        # Innerhalb des CT lesbar für Keycloak/Caddy/App (jeweils UID 1000)
        chmod 644 ca.crt server.crt server.key .marker
        echo changed
    ")
    TLS_CHANGED=0
    [[ "$tls_out" == "changed" ]] && TLS_CHANGED=1
    ok "TLS-Zertifikat für Keycloak (${CT_IP_RESOLVED}) bereit"
}

deploy_files() {
    header "Konfiguration im Container"
    pct exec "$CT_ID" -- bash -c "
        set -Eeuo pipefail
        mkdir -p '${APP_DIR}/secrets' '${APP_DIR}/keycloak-themes'
    "
    TMP_DIR="${TMP_DIR:-$(mktemp -d /tmp/sva-studio-installer.XXXXXX)}"
    chmod 700 "$TMP_DIR"
    write_env_content "$TMP_DIR/env"
    write_compose_file "$TMP_DIR/compose.yaml"
    write_caddyfile "$TMP_DIR/Caddyfile"
    write_ensure_kc_db_sql "$TMP_DIR/ensure-keycloak-db.sql"
    write_keycloak_bootstrap_script "$TMP_DIR/keycloak-bootstrap.sh"
    write_credentials_file "$TMP_DIR/credentials.txt"
    printf '%s' "$WASTE_DATABASE_PROVISIONER_PASSWORD" > "$TMP_DIR/waste_password"
    chmod 600 "$TMP_DIR/waste_password"

    pct push "$CT_ID" "$TMP_DIR/env" "${APP_DIR}/.env" --perms 600
    pct push "$CT_ID" "$TMP_DIR/compose.yaml" "${APP_DIR}/compose.yaml" --perms 644
    pct push "$CT_ID" "$TMP_DIR/Caddyfile" "${APP_DIR}/Caddyfile" --perms 644
    pct push "$CT_ID" "$TMP_DIR/ensure-keycloak-db.sql" "${APP_DIR}/ensure-keycloak-db.sql" --perms 644
    pct push "$CT_ID" "$TMP_DIR/keycloak-bootstrap.sh" "${APP_DIR}/keycloak-bootstrap.sh" --perms 700
    pct push "$CT_ID" "$TMP_DIR/credentials.txt" "${APP_DIR}/credentials.txt" --perms 600
    pct push "$CT_ID" "$TMP_DIR/waste_password" "${APP_DIR}/secrets/waste_database_provisioner_password" --perms 600
    pct exec "$CT_ID" -- bash -c "chown 1000:1000 '${APP_DIR}/secrets/waste_database_provisioner_password' && chmod 600 '${APP_DIR}/secrets/waste_database_provisioner_password'"

    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose --profile jobs config -q"
    ok "Compose-Datei, .env (0600), Keycloak-Bootstrap und Secrets geschrieben"
}

write_systemd_unit() {
    header "systemd-Unit"
    cat > "${TMP_DIR:-/tmp}/sva-studio.service" <<EOF
[Unit]
Description=${APP_NAME} (Docker Compose)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose --project-directory ${APP_DIR} -f ${APP_DIR}/compose.yaml up -d
ExecStop=/usr/bin/docker compose --project-directory ${APP_DIR} -f ${APP_DIR}/compose.yaml stop
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
    pct push "$CT_ID" "${TMP_DIR:-/tmp}/sva-studio.service" "${UNIT_PATH}" --perms 644
    pct exec "$CT_ID" -- systemctl daemon-reload
    pct exec "$CT_ID" -- systemctl enable "${SERVICE_NAME}.service"
    ok "systemd-Unit ${SERVICE_NAME}.service aktiviert (Autostart)"
}

# ── Stack starten/aktualisieren ─────────────────────────────────────────────
compose_ct() {
    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose --profile jobs $*"
}

wait_for_keycloak() {
    local i
    info "Warte auf Keycloak (${KEYCLOAK_PUBLIC_URL}) …"
    for i in $(seq 1 90); do
        if pct exec "$CT_ID" -- curl -kfsS --max-time 5 \
            "https://127.0.0.1:${KEYCLOAK_PORT}/realms/master/.well-known/openid-configuration" >/dev/null 2>&1; then
            ok "Keycloak ist erreichbar"
            return 0
        fi
        sleep 2
    done
    return 1
}

wait_for_app() {
    local i body=""
    info "Warte auf App-Health (${HEALTH_PATH}) …"
    for i in $(seq 1 60); do
        if pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:${APP_PORT}${HEALTH_PATH}" >/dev/null 2>&1; then
            ok "App antwortet auf ${HEALTH_PATH}"
            break
        fi
        sleep 2
    done
    info "Warte auf Readiness (${READY_PATH}) …"
    for i in $(seq 1 90); do
        body=$(pct exec "$CT_ID" -- curl -fsS --max-time 5 "http://127.0.0.1:${APP_PORT}${READY_PATH}" 2>/dev/null || true)
        if [[ "$body" == *'"status":"ready"'* || "$body" == *'"status": "ready"'* ]]; then
            ok "App ist bereit"
            return 0
        fi
        sleep 2
    done
    warn "Readiness nicht grün – letzte Antwort: ${body:-<keine>}"
    return 1
}

start_stack() {
    header "Stack starten"
    info "Lade Images (kann beim ersten Mal einige Minuten dauern) …"
    compose_ct "pull" || warn "Pull meldete einen Fehler – versuche Start trotzdem."

    info "Starte PostgreSQL …"
    compose_ct "up -d postgres"
    local i
    for i in $(seq 1 60); do
        if pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose exec -T postgres pg_isready -U '${POSTGRES_USER}' -d '${POSTGRES_DB}'" >/dev/null 2>&1; then
            break
        fi
        sleep 2
    done
    ok "PostgreSQL bereit"

    # Keycloak-Datenbank/Rolle idempotent anlegen (vor Keycloak-Start)
    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose exec -T postgres psql -U '${POSTGRES_USER}' -d postgres -v ON_ERROR_STOP=1 < '${APP_DIR}/ensure-keycloak-db.sql'" >/dev/null
    ok "Keycloak-Datenbank geprüft"

    info "Starte Redis und Keycloak (mit aktuellem TLS-Zertifikat) …"
    if [[ "${TLS_CHANGED:-0}" == "1" ]]; then
        compose_ct "up -d --force-recreate redis keycloak"
    else
        compose_ct "up -d redis keycloak"
    fi
    if ! wait_for_keycloak; then
        die "Keycloak antwortet nicht auf https://127.0.0.1:${KEYCLOAK_PORT}.
  Debug: pct exec ${CT_ID} -- docker compose -f ${APP_DIR}/compose.yaml logs --tail 80 keycloak"
    fi

    info "Führe Datenbank-Migrationen aus …"
    compose_ct "run --rm migrate" || die "Migrationen fehlgeschlagen (migrate)."
    ok "Migrationen abgeschlossen"

    info "Führe Bootstrap (App-DB-User, Grants, Job-Worker-Rolle) aus …"
    compose_ct "run --rm bootstrap" || die "Bootstrap fehlgeschlagen (bootstrap)."
    ok "Bootstrap abgeschlossen"

    info "Konfiguriere Keycloak (Realm, Clients, Plattform-Admin) …"
    pct exec "$CT_ID" -- bash -c "bash '${APP_DIR}/keycloak-bootstrap.sh'" || die "Keycloak-Bootstrap fehlgeschlagen."
    ok "Keycloak konfiguriert"

    info "Starte App, Provisioner und Caddy (HTTPS) …"
    if [[ "${TLS_CHANGED:-0}" == "1" ]]; then
        compose_ct "up -d --force-recreate app provisioner caddy" || die "docker compose up -d app provisioner caddy fehlgeschlagen."
    else
        compose_ct "up -d app provisioner caddy" || die "docker compose up -d app provisioner caddy fehlgeschlagen."
    fi

    wait_for_app || true
    write_systemd_unit
    pct exec "$CT_ID" -- systemctl start "${SERVICE_NAME}.service" 2>/dev/null || true
}

# ── Verifikation ────────────────────────────────────────────────────────────
verify_install() {
    header "Verifikation"
    local rc=0 code body

    if pct exec "$CT_ID" -- systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "systemd-Unit ${SERVICE_NAME}.service aktiv"
    else
        err "systemd-Unit ${SERVICE_NAME}.service NICHT aktiv"
        rc=1
    fi

    code=$(curl -ksS -o /tmp/sva-health-live.json -w '%{http_code}' --max-time 10 "https://${CT_IP_RESOLVED}${HEALTH_PATH}" || true)
    if [[ "$code" == "200" ]]; then
        ok "HTTP ${HEALTH_PATH} von außen: 200"
    else
        err "HTTP ${HEALTH_PATH} von außen: ${code:-000}"
        rc=1
    fi

    code=$(curl -ksS -o /tmp/sva-health-ready.json -w '%{http_code}' --max-time 15 "https://${CT_IP_RESOLVED}${READY_PATH}" || true)
    if [[ "$code" == "200" ]]; then
        ok "HTTP ${READY_PATH} von außen: 200"
    else
        warn "HTTP ${READY_PATH} von außen: ${code:-000} (Details: pct exec ${CT_ID} -- curl -s http://127.0.0.1:${APP_PORT}${READY_PATH})"
    fi

    code=$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP_RESOLVED}:${KEYCLOAK_PORT}/realms/master/.well-known/openid-configuration" || true)
    if [[ "$code" == "200" ]]; then
        ok "Keycloak von außen erreichbar (Port ${KEYCLOAK_PORT})"
    else
        err "Keycloak von außen nicht erreichbar: HTTP ${code:-000}"
        rc=1
    fi

    code=$(curl -ksS -o /tmp/sva-root.html -w '%{http_code}' --max-time 15 "https://${CT_IP_RESOLVED}/" || true)
    if [[ "$code" == "200" || "$code" == "302" || "$code" == "307" ]]; then
        ok "Root-UI / antwortet: HTTP ${code}"
    else
        warn "Root-UI / antwortet mit HTTP ${code:-000}"
    fi

    if (( rc != 0 )); then
        dump_ct_diagnostics
        die "Installation unvollständig – siehe Ausgabe oben."
    fi
}

summary() {
    local action="${1:-Installation}"
    printf '\n'
    ok "${APP_NAME} – ${action} abgeschlossen."
    printf '  Root-UI       : %b%s%b\n' "$BOLD" "${PUBLIC_BASE_URL}" "$NC"
    printf '  Tenant-UI     : https://%s.%s\n' "$INSTANCE_ID" "$TENANT_PARENT_DOMAIN"
    printf '                  (DNS/hosts-Eintrag: %s %s.%s)\n' "$CT_IP_RESOLVED" "$INSTANCE_ID" "$TENANT_PARENT_DOMAIN"
    printf '  Ersteinrichtung: Root-UI öffnen → anmelden → Admin ▸ Instanzen → Instanz "%s" anlegen (Realm-Modus "neu", Tenant-Admin angeben).\n' "$INSTANCE_ID"
    printf '  Hostname      : %s\n' "$CT_HOSTNAME"
    printf '  CTID          : %s\n' "$CT_ID"
    printf '  Ressourcen    : %s vCPU, %s MB RAM, %s GB Disk (%s)\n' "$CT_CORES" "$CT_MEMORY" "$CT_ROOTFS" "${CT_STORAGE:-?}"
    printf '  Update        : %s --update\n' "$ONE_LINER"
    printf '  Status        : %s --status\n' "$ONE_LINER"
    printf '  Konsole       : pct enter %s\n' "$CT_ID"
    printf '\n'
    printf '%b━━━ Schnell-Login ━━━%b\n' "${CYAN}${BOLD}" "$NC"
    printf '  IP-Adresse    : %s\n' "$CT_IP_RESOLVED"
    printf '  URL           : %s\n' "$PUBLIC_BASE_URL"
    printf '  Benutzername  : %s\n' "$STUDIO_ADMIN_USERNAME"
    printf '  Passwort      : %s\n' "$STUDIO_ADMIN_PASSWORD"
    printf '  Keycloak      : %s  (Admin: %s / %s)\n' "$KEYCLOAK_PUBLIC_URL" "$KEYCLOAK_ADMIN_USERNAME" "$KEYCLOAK_ADMIN_PASSWORD"
    if [[ -n "$CT_PASSWORD" ]]; then
        printf '  Root-PW (CT)  : %s  (wird einmal angezeigt – danach ändern!)\n' "$CT_PASSWORD"
    fi
    printf '  Zugangsdaten  : %s im Container\n' "$CRED_FILE"
}

# ── Update ──────────────────────────────────────────────────────────────────
update_install() {
    header "Update ${APP_NAME}"
    resolve_ct_id
    pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
    ensure_ct_running "$CT_ID"
    load_ct_config
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || die "Konnte die Container-IP nicht ermitteln."

    load_existing_env || die "Keine bestehende Installation gefunden (${APP_DIR}/.env fehlt in CT ${CT_ID})."
    local old_tag
    old_tag=$(env_val SVA_RELEASE_TAG)
    RESOLVED_TAG=$(resolve_release_tag "$SVA_VERSION") || die "Release-Tag '${SVA_VERSION}' ist nicht verfügbar."
    RESOLVED_IMAGE_TAG=$(resolve_image_tag "$RESOLVED_TAG")
    info "Installiert: ${old_tag:-unbekannt} → Ziel: ${RESOLVED_TAG} (Image-Tag ${RESOLVED_IMAGE_TAG})"
    [[ "$RESOLVED_IMAGE_TAG" != "latest" ]] || warn "Kein Release-Commit-Image gefunden – nutze GHCR-Tag 'latest'."
    compute_public_urls
    ensure_secrets

    TMP_DIR=$(mktemp -d /tmp/sva-studio-update.XXXXXX)
    chmod 700 "$TMP_DIR"
    ensure_tls_in_ct
    deploy_files
    install_upstream_theme "$RESOLVED_TAG"

    info "Lade neue Images …"
    compose_ct "pull" || die "docker compose pull fehlgeschlagen."
    start_stack
    verify_install
    ok "Update abgeschlossen: ${old_tag:-unbekannt} → ${RESOLVED_TAG}"
    summary "Update (${RESOLVED_TAG})"
}

# ── Status ──────────────────────────────────────────────────────────────────
status_install() {
    header "${APP_NAME} – Status"
    resolve_ct_id
    if ! pct status "$CT_ID" &>/dev/null; then
        err "Container ${CT_ID} existiert nicht."
        exit 1
    fi
    local state
    state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)
    state="${state#status: }"
    printf '  CT        : %s (%s)\n' "$CT_ID" "$state"
    if [[ "$state" != "running" ]]; then
        err "Container läuft nicht. Start: pct start ${CT_ID}"
        exit 1
    fi
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || CT_IP_RESOLVED="?"
    load_existing_env || true
    compute_public_urls
    printf '  Release   : %s (Image-Tag %s)\n' "$(env_val SVA_RELEASE_TAG)" "$(env_val SVA_IMAGE_TAG)"
    printf '  Root-UI   : %s\n' "$PUBLIC_BASE_URL"
    printf '  Tenant-UI : https://%s.%s\n' "$INSTANCE_ID" "$TENANT_PARENT_DOMAIN"
    printf '  Keycloak  : %s\n' "$KEYCLOAK_PUBLIC_URL"
    printf '  Ressourcen: %s\n' "$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^cores:|^memory:|^rootfs:/ {printf "%s=%s ", $1, $2}' || true)"

    local rc=0 code
    if pct exec "$CT_ID" -- systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "systemd-Unit ${SERVICE_NAME}.service aktiv"
    else
        err "systemd-Unit ${SERVICE_NAME}.service NICHT aktiv"
        rc=1
    fi
    echo "--- docker compose ps ---"
    pct exec "$CT_ID" -- bash -c "cd '${APP_DIR}' && docker compose ps -a" 2>/dev/null | sed 's/^/  /' || true

    code=$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP_RESOLVED}${HEALTH_PATH}" || true)
    if [[ "$code" == "200" ]]; then ok "${HEALTH_PATH}: 200"; else err "${HEALTH_PATH}: ${code:-000}"; rc=1; fi
    code=$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 15 "https://${CT_IP_RESOLVED}${READY_PATH}" || true)
    if [[ "$code" == "200" ]]; then ok "${READY_PATH}: 200"; else warn "${READY_PATH}: ${code:-000}"; fi
    code=$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 10 "https://${CT_IP_RESOLVED}:${KEYCLOAK_PORT}/realms/master/.well-known/openid-configuration" || true)
    if [[ "$code" == "200" ]]; then ok "Keycloak: 200"; else err "Keycloak: ${code:-000}"; rc=1; fi

    echo "--- Speicher im CT ---"
    pct exec "$CT_ID" -- df -h / 2>/dev/null | sed 's/^/  /' || true
    return "$rc"
}

# ── Deinstallieren ──────────────────────────────────────────────────────────
uninstall_install() {
    header "${APP_NAME} deinstallieren"
    resolve_ct_id
    if ! pct status "$CT_ID" &>/dev/null; then
        die "Container ${CT_ID} existiert nicht."
    fi
    warn "Dies löscht Container ${CT_ID} mit PostgreSQL, Redis, Keycloak und allen Daten unwiderruflich!"
    if [[ "$EXPLICIT_YES" != "true" ]]; then
        if [[ "$INTERACTIVE" == "1" ]]; then
            if ! ask_yes_no "Wirklich löschen?" n; then
                info "Abgebrochen – nichts gelöscht."
                return 0
            fi
        else
            die "Zum Deinstallieren --yes angeben (löscht Container ${CT_ID} und alle Daten)."
        fi
    fi
    if pct status "$CT_ID" 2>/dev/null | grep -q running; then
        info "Stoppe Container ${CT_ID} …"
        pct stop "$CT_ID" || true
    fi
    pct destroy "$CT_ID" --purge
    ok "Container ${CT_ID} gelöscht"
}

# ── Installationsablauf ─────────────────────────────────────────────────────
install_sva() {
    require_root
    validate_options

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
    fi
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CTID muss numerisch sein."
    ((CT_ID >= 100)) || die "CTID muss ≥ 100 sein."

    local resume=0
    if pct status "$CT_ID" &>/dev/null; then
        if ! ct_is_sva "$CT_ID"; then
            die "Container ${CT_ID} existiert bereits und gehört nicht zu ${APP_NAME} (Hostname/Beschreibung passt nicht). Bitte freie CT-ID mit --id wählen."
        fi
        ensure_ct_running "$CT_ID"
        if pct exec "$CT_ID" -- bash -c "test -f '${APP_DIR}/.env' && test -f '${APP_DIR}/compose.yaml'" 2>/dev/null; then
            warn "Container ${CT_ID} existiert bereits (${APP_NAME})."
            if [[ "$FORCE" == "true" ]] || ask_yes_no "Update von ${APP_NAME} in ${CT_ID} durchführen?" y; then
                update_install
                return 0
            fi
            info "Kein Update gewünscht – beende."
            return 0
        fi
        warn "Container ${CT_ID} existiert, die Installation ist aber unvollständig."
        if [[ "$FORCE" == "true" ]] || ask_yes_no "Installation im vorhandenen Container fortsetzen?" y; then
            resume=1
        else
            info "Abgebrochen – nichts geändert."
            return 0
        fi
    fi

    header "Upstream-Release ermitteln"
    RESOLVED_TAG=$(resolve_release_tag "$SVA_VERSION")
    RESOLVED_IMAGE_TAG=$(resolve_image_tag "$RESOLVED_TAG")
    ok "Ziel-Release: ${RESOLVED_TAG} (${UPSTREAM_OWNER}/${UPSTREAM_REPO})"
    info "Image-Tag: ghcr.io/${UPSTREAM_OWNER}/${UPSTREAM_REPO}:${RESOLVED_IMAGE_TAG}"
    [[ "$RESOLVED_IMAGE_TAG" != "latest" ]] || warn "Kein Release-Commit-Image gefunden – nutze GHCR-Tag 'latest'."

    if (( resume == 1 )); then
        if load_existing_env; then
            info "Setze unvollständige Installation in CT ${CT_ID} fort (vorhandene Secrets bleiben erhalten) …"
        fi
        ensure_secrets
        wait_for_container "$CT_ID"
        load_ct_config
    else
        generate_secrets
        select_storage
        select_template
        create_container
        wait_for_container "$CT_ID"
        load_ct_config
    fi
    CT_IP_RESOLVED=$(get_ct_ip "$CT_ID")
    [[ -n "$CT_IP_RESOLVED" ]] || die "Konnte die IP des Containers nicht ermitteln."
    ok "Container-IP: ${CT_IP_RESOLVED}"
    compute_public_urls

    TMP_DIR=$(mktemp -d /tmp/sva-studio-installer.XXXXXX)
    chmod 700 "$TMP_DIR"

    setup_base_in_ct
    ensure_tls_in_ct
    deploy_files
    install_upstream_theme "$RESOLVED_TAG"
    start_stack
    verify_install
    summary "Installation"
}

# ── Main ────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"

    if [[ "$NON_INTERACTIVE" != "true" && "$ASSUME_YES" != "true" && -t 0 && -t 1 ]]; then
        INTERACTIVE=1
    fi

    if [[ "$UPDATE" == "true" || "$UNINSTALL" == "true" || "$STATUS_CHECK" == "true" ]]; then
        require_root
        if [[ "$UPDATE" == "true" ]]; then update_install; fi
        if [[ "$STATUS_CHECK" == "true" ]]; then status_install || exit $?; fi
        if [[ "$UNINSTALL" == "true" ]]; then uninstall_install; fi
        exit 0
    fi

    prompt_install
    install_sva
}

main "$@"
