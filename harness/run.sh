#!/usr/bin/env bash
# =============================================================================
#  SvaStudio-Proxmox – Mock-Harness
#  Testet install/sva-studio.sh end-to-end gegen gemockte Proxmox-Befehle.
#  Usage: bash harness/run.sh   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/sva-studio.sh"
FAKEBIN="$HERE/bin"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

WORK=$(mktemp -d /tmp/sva-studio-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $WORK)"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

PASS=0; FAIL=0; FAILED_CASES=()
ok_case() { PASS=$((PASS + 1)); echo "  ✔ $1"; }
fail_case() { FAIL=$((FAIL + 1)); FAILED_CASES+=("$1"); echo "  ✘ $1${2:+ – $2}"; }
section() { echo; echo "▶ $*"; }

assert_eq() { if [[ "$1" == "$2" ]]; then ok_case "$3"; else fail_case "$3" "erwartet '$2', erhalten '$1'"; fi; }
assert_ne() { if [[ "$1" != "$2" ]]; then ok_case "$3"; else fail_case "$3" "unerwartet gleich '$2'"; fi; }
assert_contains() { if grep -qF -- "$2" <<< "$1"; then ok_case "$3"; else fail_case "$3" "enthält nicht: $2"; fi; }
assert_not_contains() { if grep -qF -- "$2" <<< "$1"; then fail_case "$3" "enthält unerwartet: $2"; else ok_case "$3"; fi; }
assert_file_contains() { if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then ok_case "$3"; else fail_case "$3" "Datei $1 enthält nicht: $2"; fi; }
assert_file_not_contains() { if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then fail_case "$3" "Datei $1 enthält unerwartet: $2"; else ok_case "$3"; fi; }
assert_file_exists() { if [[ -s "$1" ]]; then ok_case "$2"; else fail_case "$2" "Datei fehlt/leer: $1"; fi; }

new_state() {
  local st="$WORK/$1"
  rm -rf "$st"; mkdir -p "$st"
  echo "$st"
}
run_installer() { # state args...
  local st="$1"; shift
  OUT=$(unshare -rm env -i \
    PATH="$FAKEBIN:/usr/bin:/bin" \
    HOME=/root TERM=dumb LC_ALL=C \
    HARNESS_STATE="$st" HARNESS_CT_IP="10.0.0.200" \
    bash "$SCRIPT" "$@" 2>&1)
  RC=$?
  OUT=$(printf '%s' "$OUT" | sed -E $'s/\x1b\\[[0-9;]*m//g')
}
preseed_sva_ct() { # state id hostname [running|stopped]
  local st="$1" id="$2" host="$3" status="${4:-running}"
  echo "$id $status $host" >> "$st/ct_list"
  cat > "$st/ct_config_${id}" <<CFG
hostname: ${host}
description: SVA Studio – smart-village-solutions/sva-studio (EUPL-1.2), SvaStudioServer Installer v1.0.0
rootfs: local:${id}/vm-${id}-disk-0.raw,size=12G
unprivileged: 1
onboot: 1
cores: 2
memory: 4096
swap: 2048
net0: name=eth0,bridge=vmbr0,ip=dhcp
CFG
}

# =============================================================================
section "Statische Prüfungen"
# =============================================================================
if bash -n "$SCRIPT" 2>/tmp/sva-harness-bashn.err; then ok_case "bash -n Installer"; else fail_case "bash -n Installer" "$(cat /tmp/sva-harness-bashn.err)"; fi
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$SCRIPT" >/tmp/sva-harness-sc.out 2>&1; then ok_case "shellcheck Installer (-S warning)"; else fail_case "shellcheck Installer" "$(head -n 6 /tmp/sva-harness-sc.out | tr '\n' ' ')"; fi
fi
assert_file_contains "$SCRIPT" 'https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh' "ONE_LINER zeigt auf veröffentlichtes Repo"
assert_file_contains "$SCRIPT" 'wget --no-cache --no-cookies --header="Cache-Control: no-cache"' "ONE_LINER nutzt Cache-Bypass"
assert_file_contains "$SCRIPT" 'FALLBACK_RELEASE_TAG="studio-v1.9.0"' "Fallback-Release-Tag gepinnt"
assert_file_contains "$SCRIPT" 'KEYCLOAK_IMAGE_TAG="${KEYCLOAK_IMAGE_TAG:-26.7.2}"' "Keycloak-Image-Tag gepinnt"
assert_file_contains "$SCRIPT" '--cache=local' "Keycloak startet mit lokalem Cache (Single-Node)"
assert_file_contains "$SCRIPT" 'realms/master/.well-known/openid-configuration HTTP/1.0' "Keycloak-Healthcheck nutzt Port 8080"
assert_file_contains "$SCRIPT" 'SVA_INSTANCE_PROVISIONER_INTERNAL_BASE_URL: http://provisioner:3000' "Provisioner-Proxy intern verdrahtet"
assert_file_contains "$SCRIPT" 'synchronous_commit=off' "Postgres-Tuning für schnelle Realm-Anlage"
assert_file_contains "$SCRIPT" '_sva_warmup' "Keycloak-Warmup gegen 5s-Timeout beim Realm-Anlegen"
assert_file_contains "$SCRIPT" 'NODE_EXTRA_CA_CERTS' "CA-Zertifikat für App/Provisioner vertraut"
assert_file_contains "$SCRIPT" 'TLS_CHANGED' "TLS-Änderung steuert force-recreate"
assert_not_contains "$SCRIPT" 'force-recreate redis keycloak"$' "kein bedingungsloses force-recreate"

HELP1=$(unshare -rm env -i PATH="$FAKEBIN:/usr/bin:/bin" HOME=/root TERM=dumb bash -c "$(cat "$SCRIPT")" --help 2>&1); RC1=$?
assert_eq "$RC1" "0" "--help via bash -c (direkt) → Exit 0"
assert_contains "$HELP1" "SVA Studio" "--help zeigt Titel"
assert_contains "$HELP1" "https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh" "--help zeigt One-Liner-URL"
assert_contains "$HELP1" "--update" "--help zeigt --update"
assert_contains "$HELP1" "--instance-id" "--help zeigt --instance-id"
assert_contains "$HELP1" "--parent-domain" "--help zeigt --parent-domain"
assert_contains "$HELP1" "--keycloak-port" "--help zeigt --keycloak-port"
assert_contains "$HELP1" "unprivilegierten LXC-Container" "--help erklärt unprivilegierten LXC"
HELP2=$(unshare -rm env -i PATH="$FAKEBIN:/usr/bin:/bin" HOME=/root TERM=dumb bash -c "$(cat "$SCRIPT")" -- --help 2>&1); RC2=$?
assert_eq "$RC2" "0" "--help via bash -c '-- --help' → Exit 0"
assert_contains "$HELP2" "--version" "--help zeigt --version"

# =============================================================================
section "Argument-/Eingabe-Validierung"
# =============================================================================
st=$(new_state val)
run_installer "$st" --gibtsnicht; assert_eq "$RC" "1" "Unbekannte Option → Exit 1"; assert_contains "$OUT" "Unbekannte Option" "Unbekannte Option wird gemeldet"
run_installer "$st" --non-interactive --rootfs 4; assert_eq "$RC" "1" "Disk 4 GB → Exit 1"; assert_contains "$OUT" "mindestens 10 GB" "Disk-Fehlermeldung"
run_installer "$st" --non-interactive --memory 1024; assert_eq "$RC" "1" "RAM 1024 MB → Exit 1"; assert_contains "$OUT" "mindestens 2048 MB" "RAM-Fehlermeldung"
run_installer "$st" --non-interactive --cores 0; assert_eq "$RC" "1" "Cores 0 → Exit 1"
run_installer "$st" --non-interactive --port 80; assert_eq "$RC" "1" "Port 80 → Exit 1"; assert_contains "$OUT" "1024" "Port-Fehlermeldung nennt Bereich"
run_installer "$st" --non-interactive --port 8443 --keycloak-port 8443; assert_eq "$RC" "1" "Port-Kollision → Exit 1"
run_installer "$st" --non-interactive --instance-id 'Demo!' ; assert_eq "$RC" "1" "Ungültige Instanz-ID → Exit 1"
run_installer "$st" --non-interactive --instance-id studio; assert_eq "$RC" "1" "Reservierte Instanz-ID studio → Exit 1"
run_installer "$st" --non-interactive --instance-id auth; assert_eq "$RC" "1" "Reservierte Instanz-ID auth → Exit 1"
run_installer "$st" --non-interactive --parent-domain local; assert_eq "$RC" "1" "Parent-Domain ohne Punkt → Exit 1"
run_installer "$st" --non-interactive --hostname 'Bad_Host'; assert_eq "$RC" "1" "Ungültiger Hostname → Exit 1"
run_installer "$st" --non-interactive --ip '999.1.1.1/24'; assert_eq "$RC" "1" "Ungültige CIDR → Exit 1"
run_installer "$st" --non-interactive --ip '10.0.0.88/24' --gateway 'nope'; assert_eq "$RC" "1" "Ungültiges Gateway → Exit 1"
echo "aarch64" > "$st/uname_m"
run_installer "$st" --non-interactive --id 150; assert_eq "$RC" "1" "arm64-Host → Exit 1"; assert_contains "$OUT" "nur für amd64" "Architektur-Fehlermeldung"

st=$(new_state val-storage)
run_installer "$st" --non-interactive --id 150 --storage doesnotexist; assert_eq "$RC" "1" "Unbekannter Storage → Exit 1"; assert_contains "$OUT" "existiert nicht" "Storage-Fehlermeldung"
st=$(new_state val-storage-none); echo "none" > "$st/pvesm_mode"
run_installer "$st" --non-interactive --id 150; assert_eq "$RC" "1" "Kein Storage mit genug Platz → Exit 1"; assert_contains "$OUT" "Kein Storage hat genug freien Platz" "Reserve-Fehlermeldung"

st=$(new_state foreign)
echo "126 running other-app" > "$st/ct_list"
cat > "$st/ct_config_126" <<'CFG'
hostname: other-app
description: Fremder Container
rootfs: local:126/vm-126-disk-0.raw,size=8G
unprivileged: 1
onboot: 0
cores: 1
memory: 512
swap: 512
net0: name=eth0,bridge=vmbr0,ip=dhcp
CFG
run_installer "$st" --non-interactive --id 126
assert_eq "$RC" "1" "Fremder CT 126 → Exit 1"; assert_contains "$OUT" "gehört nicht zu" "Fremd-CT-Meldung"
if [[ -f "$st/ct_destroyed_log" ]]; then fail_case "Fremder CT bleibt unangetastet"; else ok_case "Fremder CT bleibt unangetastet"; fi
if [[ -f "$st/ct_created" ]]; then fail_case "Kein pct create auf fremdem CT"; else ok_case "Kein pct create auf fremdem CT"; fi

# =============================================================================
section "Frische Installation (Default, Storage-Fallback local, DHCP)"
# =============================================================================
st=$(new_state install)
echo "150" > "$st/nextid"
run_installer "$st" --non-interactive --id 150
assert_eq "$RC" "0" "Install Default → Exit 0"
assert_contains "$OUT" "SVA Studio – Installation abgeschlossen." "Summary: Erfolgsmeldung"
assert_contains "$OUT" "Root-UI       : https://10.0.0.200" "Summary: Root-UI HTTPS"
assert_contains "$OUT" "Tenant-UI     : https://demo.sva.local" "Summary: Tenant-UI"
assert_contains "$OUT" "DNS/hosts-Eintrag: 10.0.0.200 demo.sva.local" "Summary: hosts-Hinweis"
assert_contains "$OUT" "Keycloak      : https://10.0.0.200:8443" "Summary: Keycloak-URL"
assert_contains "$OUT" "Schnell-Login" "Summary: Schnell-Login-Block"
assert_contains "$OUT" "IP-Adresse    : 10.0.0.200" "Summary: Login-Block IP"
assert_contains "$OUT" "URL           : https://10.0.0.200" "Summary: Login-Block URL"
assert_contains "$OUT" "Benutzername  : admin" "Summary: Login-Block Benutzername"
assert_contains "$OUT" "Passwort      : " "Summary: Login-Block Passwort"
assert_contains "$OUT" "Keycloak      : https://10.0.0.200:8443  (Admin: admin / " "Summary: Login-Block Keycloak-Admin"
assert_contains "$OUT" "Root-PW (CT)  : " "Summary: Login-Block Root-PW"
ql_line=$(grep -n 'Schnell-Login' <<< "$OUT" | head -1 | cut -d: -f1)
konsole_line=$(grep -n 'Konsole' <<< "$OUT" | head -1 | cut -d: -f1)
if [[ -n "$ql_line" && -n "$konsole_line" && "$ql_line" -gt "$konsole_line" ]]; then ok_case "Summary: Schnell-Login steht am Ende"; else fail_case "Summary: Schnell-Login steht am Ende" "Schnell-Login nicht nach Konsole"; fi
assert_contains "$OUT" "Ersteinrichtung" "Summary: Ersteinrichtung"
assert_contains "$OUT" "CTID          : 150" "Summary: CTID 150"
assert_contains "$OUT" "Ressourcen    : 2 vCPU, 4096 MB RAM, 12 GB Disk (local)" "Summary: Ressourcen + Storage"
assert_contains "$OUT" "Zugangsdaten  : /opt/sva-studio/credentials.txt" "Summary: Credentials-Pfad"
assert_contains "$OUT" "Update        : bash -c" "Summary: Update-Einzeiler"
assert_contains "$OUT" "Status        : bash -c" "Summary: Status-Einzeiler"
assert_contains "$OUT" "Storage automatisch gewählt: local" "Storage-Fallback auf local"
assert_contains "$OUT" "Thin-Pool hatte nicht genug Reserve" "Reserve-Hinweis bei Storage-Wahl"
assert_not_contains "$OUT" "schlugen fehl" "keine Fehlermeldung"

assert_file_exists "$st/files/opt/sva-studio/.env" "Env-Datei gepusht"
assert_file_exists "$st/files/opt/sva-studio/compose.yaml" "compose.yaml gepusht"
assert_file_exists "$st/files/opt/sva-studio/Caddyfile" "Caddyfile gepusht"
assert_file_exists "$st/files/opt/sva-studio/ensure-keycloak-db.sql" "ensure-keycloak-db.sql gepusht"
assert_file_exists "$st/files/opt/sva-studio/keycloak-bootstrap.sh" "keycloak-bootstrap.sh gepusht"
assert_file_exists "$st/files/opt/sva-studio/credentials.txt" "credentials.txt gepusht"
assert_file_exists "$st/files/opt/sva-studio/secrets/waste_database_provisioner_password" "Provisioner-Secret gepusht"
assert_file_exists "$st/files/etc/systemd/system/sva-studio.service" "systemd-Unit gepusht"

C="$st/files/opt/sva-studio/compose.yaml"
E="$st/files/opt/sva-studio/.env"
B="$st/files/opt/sva-studio/keycloak-bootstrap.sh"
K="$st/files/opt/sva-studio/Caddyfile"
U="$st/files/etc/systemd/system/sva-studio.service"
R="$st/files/opt/sva-studio/credentials.txt"
assert_file_contains "$C" 'ghcr.io/smart-village-solutions/sva-studio:${SVA_IMAGE_TAG' "Compose: offizielles GHCR-Image"
assert_file_contains "$C" 'quay.io/keycloak/keycloak:${KEYCLOAK_IMAGE_TAG:-26.7.2}' "Compose: Keycloak 26.7.2"
assert_file_contains "$C" 'postgres:16-alpine' "Compose: Postgres 16"
assert_file_contains "$C" 'redis:7-alpine' "Compose: Redis 7"
assert_file_contains "$C" 'caddy:2-alpine' "Compose: Caddy TLS"
assert_file_contains "$C" '127.0.0.1:${APP_PORT:-3000}:3000' "Compose: App nur auf Loopback veröffentlicht"
assert_file_contains "$C" '"${KEYCLOAK_PORT:-8443}:8443"' "Compose: Keycloak-HTTPS-Port veröffentlicht"
assert_file_contains "$C" '--cache=local' "Compose: Keycloak local cache"
assert_file_contains "$C" '--https-certificate-file=/etc/sva-studio/tls/server.crt' "Compose: Keycloak TLS-Zertifikat"
assert_file_contains "$C" 'NODE_EXTRA_CA_CERTS: /etc/sva-studio/tls/ca.crt' "Compose: CA für App/Provisioner"
assert_file_contains "$C" 'SVA_INSTANCE_PROVISIONER_INTERNAL_BASE_URL: http://provisioner:3000' "Compose: Provisioner-Proxy"
assert_file_contains "$C" 'SVA_TRUST_FORWARDED_HEADERS: "true"' "Compose: Forwarded Headers"
assert_file_contains "$C" 'synchronous_commit=off' "Compose: Postgres synchronous_commit=off"
assert_file_contains "$C" '${SVA_INSTANCE_ID:-demo}.${SVA_PARENT_DOMAIN:-sva.local}:${SVA_HOST_IP:-127.0.0.1}' "Compose: extra_hosts für Tenant-Host"
assert_file_contains "$C" '/sva-kern2.jar:/opt/keycloak/providers/sva-kern2.jar:ro' "Compose: Theme-JAR gemountet"
assert_file_contains "$C" '127.0.0.1/8080' "Compose: Keycloak-Healthcheck auf 8080"
assert_file_contains "$C" 'profiles: ["jobs"]' "Compose: Migrate/Bootstrap als Jobs-Profil"
assert_file_contains "$K" 'tls /etc/sva-studio/tls/server.crt /etc/sva-studio/tls/server.key' "Caddyfile: TLS-Zertifikat"
assert_file_contains "$K" 'reverse_proxy app:3000' "Caddyfile: Reverse Proxy auf App"
assert_file_contains "$K" 'auto_https off' "Caddyfile: kein Auto-HTTPS"
assert_file_contains "$E" 'SVA_IMAGE_TAG=589c6ea79cc3bb46d1eb509089f572d741d515d4' "Env: Commit-SHA als Image-Tag"
assert_file_contains "$E" 'SVA_RELEASE_TAG=studio-v1.9.0' "Env: Release-Tag"
assert_file_contains "$E" 'SVA_RUNTIME_PROFILE=studio' "Env: Runtime-Profil studio"
assert_file_contains "$E" 'SVA_PUBLIC_BASE_URL=https://10.0.0.200' "Env: PUBLIC_BASE_URL"
assert_file_contains "$E" 'KEYCLOAK_PUBLIC_URL=https://10.0.0.200:8443' "Env: KEYCLOAK_PUBLIC_URL"
assert_file_contains "$E" 'SVA_PARENT_DOMAIN=sva.local' "Env: Parent-Domain"
assert_file_contains "$E" 'SVA_ALLOWED_INSTANCE_IDS=demo' "Env: erlaubte Instanz-ID"
assert_file_contains "$E" 'SVA_STUDIO_ROOT_HOST=10.0.0.200' "Env: Root-Host"
assert_file_contains "$E" 'IAM_PII_KEYRING_JSON={"k1":"' "Env: PII-Keyring JSON"
assert_file_contains "$E" 'SVA_AUTH_REDIRECT_URI=https://10.0.0.200/auth/callback' "Env: Redirect-URI"
assert_file_contains "$B" 'KC_URL='\''https://127.0.0.1:8443'\''' "Bootstrap: Keycloak HTTPS"
assert_file_contains "$B" "REALM='sva-studio'" "Bootstrap: Plattform-Realm"
assert_file_contains "$B" 'sva-studio-iam-service' "Bootstrap: IAM-Service-Client"
assert_file_contains "$B" 'sva-studio-provisioner' "Bootstrap: Provisioner-Client"
assert_file_contains "$B" "master-realm" "Bootstrap: master-realm-Rollen"
assert_file_contains "$B" '_sva_warmup' "Bootstrap: Keycloak-Warmup"
assert_file_contains "$B" 'https://10.0.0.200/auth/callback' "Bootstrap: Plattform-Redirect"
assert_file_contains "$R" 'ROOT_UI=https://10.0.0.200' "Credentials: Root-UI"
assert_file_contains "$R" 'TENANT_URL=https://demo.sva.local' "Credentials: Tenant-UI"
assert_file_contains "$R" 'KEYCLOAK_URL=https://10.0.0.200:8443' "Credentials: Keycloak"
assert_file_contains "$U" 'Type=oneshot' "systemd: Oneshot-Service"
assert_file_contains "$U" 'RemainAfterExit=yes' "systemd: RemainAfterExit"
assert_file_contains "$U" 'ExecStart=/usr/bin/docker compose --project-directory /opt/sva-studio -f /opt/sva-studio/compose.yaml up -d' "systemd: Compose up"
assert_file_contains "$U" 'WantedBy=multi-user.target' "systemd: Autostart-Ziel"

A="$st/ct_create_args"
assert_file_contains "$A" "id=150" "CT: ID 150"
assert_file_contains "$A" "hostname=sva-studio" "CT: Hostname sva-studio"
assert_file_contains "$A" "unprivileged=1" "CT: unprivileged"
assert_file_contains "$A" "features=nesting=1,keyctl=1" "CT: Features nesting+keyctl"
assert_file_contains "$A" "onboot=1" "CT: onboot 1"
assert_file_contains "$A" "rootfs=local:12" "CT: Fallback-Disk auf local:12"
assert_file_contains "$A" "net0=name=eth0,bridge=vmbr0,ip=dhcp" "CT: DHCP-Netz"
assert_file_contains "$A" "cores=2" "CT: 2 vCPU"
assert_file_contains "$A" "memory=4096" "CT: 4096 MB RAM"
assert_file_contains "$A" "swap=2048" "CT: 2048 MB Swap"
assert_file_contains "$A" "start=1" "CT: start=1"
assert_file_contains "$A" "debian-13-standard_13.6-1_amd64.tar.zst" "CT: Debian-13-Template"
assert_file_contains "$st/compose.log" "pull" "Ablauf: Images gepullt"
assert_file_contains "$st/compose.log" "run --rm migrate" "Ablauf: Migrationen"
assert_file_contains "$st/compose.log" "run --rm bootstrap" "Ablauf: Bootstrap"
assert_file_contains "$st/compose.log" "up -d postgres" "Ablauf: Postgres gestartet"
assert_file_contains "$st/compose.log" "up -d --force-recreate redis keycloak" "Frisch: Keycloak force-recreate (neues TLS)"
assert_file_contains "$st/compose.log" "up -d --force-recreate app provisioner caddy" "Frisch: App/Provisioner/Caddy force-recreate"
assert_contains "$OUT" "TLS-Zertifikat für Keycloak (10.0.0.200) bereit" "TLS-Zertifikat erzeugt"
assert_contains "$OUT" "Keycloak-Theme-JAR bereit" "Theme-JAR erstellt"
assert_contains "$OUT" "systemd-Unit sva-studio.service aktiv" "systemd-Unit in Verifikation aktiv"
assert_contains "$OUT" "HTTP /health/live von außen: 200" "Verifikation: /health/live 200"
assert_contains "$OUT" "HTTP /health/ready von außen: 200" "Verifikation: /health/ready 200"
assert_contains "$OUT" "Root-UI / antwortet: HTTP 200" "Verifikation: Root-UI 200"

# =============================================================================
section "Custom-Installation (Thin-Pool, statische IP, Ports/Domain/Instanz)"
# =============================================================================
st=$(new_state custom)
echo "thin" > "$st/pvesm_mode"; echo "151" > "$st/nextid"
run_installer "$st" --non-interactive --id 151 --hostname sva-test --cores 4 --memory 6144 --swap 1024 \
  --ip 10.0.0.88/24 --gateway 10.0.0.1 --port 8088 --keycloak-port 8444 \
  --instance-id stadt --parent-domain example.org --password 'Sup3rRootPw' --version studio-v1.9.0
assert_eq "$RC" "0" "Custom-Install → Exit 0"
assert_contains "$OUT" "Storage automatisch gewählt: local-lvm" "Custom: Thin-Pool wegen Reserve gewählt"
assert_contains "$OUT" "Root-UI       : https://10.0.0.88" "Custom: Root-UI mit statischer IP"
assert_contains "$OUT" "Tenant-UI     : https://stadt.example.org" "Custom: Tenant-UI mit Custom-Domain"
assert_contains "$OUT" "Keycloak      : https://10.0.0.88:8444" "Custom: Keycloak-Port 8444"
assert_contains "$OUT" "10.0.0.88 stadt.example.org" "Custom: hosts-Hinweis"
assert_contains "$OUT" "Root-PW (CT)  : Sup3rRootPw" "Custom: Root-Passwort im Summary"
assert_contains "$OUT" "IP-Adresse    : 10.0.0.88" "Custom: Login-Block IP"
assert_contains "$OUT" "Benutzername  : admin" "Custom: Login-Block Benutzername"
assert_contains "$OUT" "Passwort      : " "Custom: Login-Block Passwort"
assert_contains "$OUT" "CTID          : 151" "Custom: CTID 151"
assert_contains "$OUT" "4 vCPU, 6144 MB RAM, 12 GB Disk (local-lvm)" "Custom: Ressourcen"
A="$st/ct_create_args"
assert_file_contains "$A" "id=151" "Custom CT: ID"
assert_file_contains "$A" "hostname=sva-test" "Custom CT: Hostname"
assert_file_contains "$A" "cores=4" "Custom CT: 4 vCPU"
assert_file_contains "$A" "memory=6144" "Custom CT: 6144 MB"
assert_file_contains "$A" "swap=1024" "Custom CT: 1024 MB Swap"
assert_file_contains "$A" "rootfs=local-lvm:12" "Custom CT: Thin-Pool-Disk"
assert_file_contains "$A" "net0=name=eth0,bridge=vmbr0,ip=10.0.0.88/24,gw=10.0.0.1" "Custom CT: statische IP + Gateway"
assert_file_contains "$A" "password=Sup3rRootPw" "Custom CT: Root-Passwort"
C="$st/files/opt/sva-studio/compose.yaml"; E="$st/files/opt/sva-studio/.env"; B="$st/files/opt/sva-studio/keycloak-bootstrap.sh"
assert_file_contains "$C" '127.0.0.1:${APP_PORT:-3000}:3000' "Custom Compose: App-Port aus .env"
assert_file_contains "$E" 'APP_PORT=8088' "Custom Env: APP_PORT"
assert_file_contains "$E" 'KEYCLOAK_PORT=8444' "Custom Env: KEYCLOAK_PORT"
assert_file_contains "$E" 'SVA_PUBLIC_BASE_URL=https://10.0.0.88' "Custom Env: Public URL"
assert_file_contains "$E" 'KEYCLOAK_PUBLIC_URL=https://10.0.0.88:8444' "Custom Env: Keycloak URL"
assert_file_contains "$E" 'SVA_PARENT_DOMAIN=example.org' "Custom Env: Parent-Domain"
assert_file_contains "$E" 'SVA_ALLOWED_INSTANCE_IDS=stadt' "Custom Env: Instanz-ID"
assert_file_contains "$E" 'SVA_AUTH_REDIRECT_URI=https://10.0.0.88/auth/callback' "Custom Env: Redirect-URI"
assert_file_contains "$B" 'https://10.0.0.88/auth/callback' "Custom Bootstrap: Redirect-URI"

# =============================================================================
section "Update (Secrets/Daten bleiben, kein unnötiges Recreate)"
# =============================================================================
st="$WORK/install"
cp "$st/files/opt/sva-studio/.env" "$st/env_before"
rm -f "$st/recreate.log"
run_installer "$st" --update --id 150 --non-interactive
assert_eq "$RC" "0" "--update → Exit 0"
assert_contains "$OUT" "Update abgeschlossen: studio-v1.9.0 → studio-v1.9.0" "Update: Abschlussmeldung"
assert_contains "$OUT" "SVA Studio – Update (studio-v1.9.0) abgeschlossen." "Update: Summary"
if [[ -f "$st/files/opt/sva-studio/.env" ]] && cmp -s "$st/env_before" "$st/files/opt/sva-studio/.env"; then ok_case "Update: .env/SECRETS unverändert"; else fail_case "Update: .env/SECRETS unverändert" ".env hat sich geändert"; fi
create_count=$(grep -c "^pct create " "$st/pct.log" || true)
assert_eq "$create_count" "1" "Update: kein neuer pct create"
if [[ -f "$st/recreate.log" ]] && [[ -s "$st/recreate.log" ]]; then fail_case "Update: kein force-recreate ohne TLS-Änderung" "$(head -n1 "$st/recreate.log")"; else ok_case "Update: kein force-recreate ohne TLS-Änderung"; fi
assert_file_contains "$st/compose.log" "docker compose --profile jobs pull" "Update: Images gepullt"
assert_contains "$OUT" "Keycloak ist erreichbar" "Update: Keycloak-Wartecheck"

# Update mit geändertem TLS-Marker → force-recreate
touch "$st/force_tls"; : > "$st/recreate.log"
run_installer "$st" --update --id 150 --non-interactive
assert_eq "$RC" "0" "--update mit neuer TLS-Erkennung → Exit 0"
assert_file_contains "$st/recreate.log" "up -d --force-recreate redis keycloak" "TLS-Wechsel: Keycloak wird neu erstellt"
assert_file_contains "$st/recreate.log" "up -d --force-recreate app provisioner caddy" "TLS-Wechsel: App/Provisioner/Caddy neu erstellt"
rm -f "$st/force_tls"

# Update ohne Container
st2=$(new_state update-none)
run_installer "$st2" --update --id 999 --non-interactive
assert_ne "$RC" "0" "--update ohne Container → Exit != 0"
assert_contains "$OUT" "existiert nicht" "Update: klare Fehlermeldung"

# Update über Install-Aufruf auf bestehendem SVA-Container (Non-interactive → Update)
st3=$(new_state existing-sva); preseed_sva_ct "$st3" 150 sva-studio
cp -a "$WORK/install/files" "$st3/files"
cp -a "$WORK/install/ct_config_150" "$st3/ct_config_150" 2>/dev/null || true
cp -a "$WORK/install/tls_marker" "$st3/tls_marker" 2>/dev/null || true
run_installer "$st3" --non-interactive --id 150
assert_eq "$RC" "0" "Bestehender SVA-CT + --non-interactive → Update"
if [[ -f "$st3/ct_created" ]]; then fail_case "Bestehender CT: kein neuer pct create"; else ok_case "Bestehender CT: kein neuer pct create"; fi
assert_contains "$OUT" "Update abgeschlossen" "Bestehender CT: Update-Meldung"

# Update schlägt fehl, wenn Pull bricht
st4=$(new_state update-pullfail); preseed_sva_ct "$st4" 150 sva-studio
cp -a "$WORK/install/files" "$st4/files"; cp -a "$WORK/install/tls_marker" "$st4/tls_marker" 2>/dev/null || true
touch "$st4/fail_pull"
run_installer "$st4" --update --id 150 --non-interactive
assert_ne "$RC" "0" "Update mit Pull-Fehler → Exit != 0"
assert_contains "$OUT" "docker compose pull fehlgeschlagen" "Update: Pull-Fehler wird gemeldet"

# =============================================================================
section "Status"
# =============================================================================
st="$WORK/install"
run_installer "$st" --status --id 150 --non-interactive
assert_eq "$RC" "0" "--status --id 150 → Exit 0"
assert_contains "$OUT" "CT        : 150 (running)" "Status: CT + Zustand"
assert_contains "$OUT" "Release   : studio-v1.9.0" "Status: Release"
assert_contains "$OUT" "Root-UI   : https://10.0.0.200" "Status: Root-UI"
assert_contains "$OUT" "Tenant-UI : https://demo.sva.local" "Status: Tenant-UI"
assert_contains "$OUT" "Keycloak  : https://10.0.0.200:8443" "Status: Keycloak-URL"
assert_contains "$OUT" "systemd-Unit sva-studio.service aktiv" "Status: systemd aktiv"
assert_contains "$OUT" "/health/live: 200" "Status: /health/live 200"
assert_contains "$OUT" "/health/ready: 200" "Status: /health/ready 200"
assert_contains "$OUT" "Keycloak: 200" "Status: Keycloak 200"
assert_contains "$OUT" "sva-studio-app-1" "Status: compose ps"
run_installer "$st" --status --non-interactive
assert_eq "$RC" "0" "--status ohne --id (Auto-Erkennung per Hostname) → Exit 0"
assert_contains "$OUT" "CT        : 150 (running)" "Status Auto: CT 150"
st5=$(new_state status-none)
run_installer "$st5" --status --id 999 --non-interactive
assert_ne "$RC" "0" "--status ohne Container → Exit != 0"
assert_contains "$OUT" "existiert nicht" "Status: Fehlermeldung"

# =============================================================================
section "Deinstallation"
# =============================================================================
st6=$(new_state uninstall); preseed_sva_ct "$st6" 150 sva-studio; cp -a "$WORK/install/files" "$st6/files"
run_installer "$st6" --uninstall --id 150 --non-interactive
assert_ne "$RC" "0" "--uninstall ohne --yes (non-interactive) → Exit != 0"
assert_contains "$OUT" "--yes angeben" "Uninstall: Hinweis auf --yes"
if grep -q "^150 " "$st6/ct_list" 2>/dev/null; then ok_case "Uninstall ohne --yes: CT bleibt"; else fail_case "Uninstall ohne --yes: CT bleibt"; fi
run_installer "$st6" --uninstall --id 150 --yes --non-interactive
assert_eq "$RC" "0" "--uninstall --yes → Exit 0"
assert_file_contains "$st6/ct_destroyed_log" "destroyed 150" "Uninstall: pct destroy 150"
if grep -q "^150 " "$st6/ct_list" 2>/dev/null; then fail_case "Uninstall: CT aus Liste entfernt"; else ok_case "Uninstall: CT aus Liste entfernt"; fi
st7=$(new_state uninstall-none)
run_installer "$st7" --uninstall --id 999 --yes --non-interactive
assert_ne "$RC" "0" "--uninstall ohne Container → Exit != 0"

# =============================================================================
section "Fehlerpfade"
# =============================================================================
st=$(new_state fail-create); echo "160" > "$st/nextid"; touch "$st/fail_create"
run_installer "$st" --non-interactive --id 160
assert_ne "$RC" "0" "pct create schlägt fehl → Exit != 0"
assert_contains "$OUT" "Installationsfehler" "Fehlerkette: Installationsfehler"
assert_contains "$OUT" "pct create" "Fehlerkette: pct create sichtbar"

st=$(new_state fail-kc); echo "161" > "$st/nextid"; touch "$st/fail_keycloak"
run_installer "$st" --non-interactive --id 161
assert_ne "$RC" "0" "Keycloak nicht erreichbar → Exit != 0"
assert_contains "$OUT" "Keycloak antwortet nicht" "Keycloak-Fehler wird gemeldet"

st=$(new_state fail-live); echo "162" > "$st/nextid"; echo "500" > "$st/live_code"
run_installer "$st" --non-interactive --id 162
assert_ne "$RC" "0" "/health/live 500 → Exit != 0"
assert_contains "$OUT" "HTTP /health/live von außen: 500" "Verifikation meldet 500"
assert_contains "$OUT" "Installation unvollständig" "Verifikation bricht ab"

st=$(new_state fail-service); echo "163" > "$st/nextid"; touch "$st/fail_service"
run_installer "$st" --non-interactive --id 163
assert_ne "$RC" "0" "systemd-Unit inaktiv → Exit != 0"
assert_contains "$OUT" "systemd-Unit sva-studio.service NICHT aktiv" "Service-Fehler wird gemeldet"

st=$(new_state fail-bootstrap); echo "164" > "$st/nextid"; touch "$st/fail_bootstrap"
run_installer "$st" --non-interactive --id 164
assert_ne "$RC" "0" "Keycloak-Bootstrap-Schritt fehlgeschlagen → Exit != 0"
assert_contains "$OUT" "Keycloak-Bootstrap fehlgeschlagen" "Bootstrap-Fehler wird gemeldet"

st=$(new_state fail-migrate); echo "165" > "$st/nextid"; touch "$st/fail_migrate"
run_installer "$st" --non-interactive --id 165
assert_ne "$RC" "0" "Migration fehlgeschlagen → Exit != 0"
assert_contains "$OUT" "Migrationen fehlgeschlagen" "Migrations-Fehler wird gemeldet"

# =============================================================================
section "Fallbacks (GitHub-API, GHCR/git, DNS)"
# =============================================================================
st=$(new_state fallback-ghapi); echo "170" > "$st/nextid"; touch "$st/fail_github_api"
run_installer "$st" --non-interactive --id 170
assert_eq "$RC" "0" "GitHub-API-Fehler → Fallback auf Release-Redirect"
assert_file_contains "$st/files/opt/sva-studio/.env" "SVA_RELEASE_TAG=studio-v1.9.0" "Fallback: Tag aus Redirect"

st=$(new_state fallback-latest); echo "171" > "$st/nextid"; touch "$st/fail_git"
run_installer "$st" --non-interactive --id 171
assert_eq "$RC" "0" "git ls-remote-Fehler → Fallback latest"
assert_file_contains "$st/files/opt/sva-studio/.env" "SVA_IMAGE_TAG=latest" "Fallback: Image-Tag latest"
assert_contains "$OUT" "nutze GHCR-Tag 'latest'" "Fallback: Warnung latest"

st=$(new_state fallback-dns); echo "172" > "$st/nextid"; touch "$st/dnsfail"
run_installer "$st" --non-interactive --id 172
assert_eq "$RC" "0" "DNS-Fehler im CT → Fallback-Resolver"
assert_contains "$OUT" "DNS-Fallback aktiv" "DNS-Fallback-Meldung"

# =============================================================================
echo
echo "════════════════════════════════════════════════════════════"
if (( FAIL == 0 )); then
  echo "✔ Alle ${PASS} Harness-Checks grün."
  exit 0
else
  echo "✘ ${FAIL} Fehler, ${PASS} grün."
  printf '  - %s\n' "${FAILED_CASES[@]}"
  exit 1
fi
