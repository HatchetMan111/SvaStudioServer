# SvaStudio-Proxmox

Ein-Klick-Installer für [SVA Studio](https://github.com/smart-village-solutions/sva-studio)
(`smart-village-solutions/sva-studio`, EUPL-1.2) auf **Proxmox VE** – als
unprivilegierter LXC-Container mit Docker Compose, PostgreSQL, Redis,
eingebettetem Keycloak (OIDC) und TLS-Reverse-Proxy (Caddy).

> Kein offizielles community-scripts-Script vorhanden (geprüft am 2026-12-21).
> Dieses Repo ist ein eigenständiger, community-scripts-naher Installer.

## Features

- **One-Click**: LXC anlegen, Docker CE + Compose installieren, Stack starten,
  Keycloak einrichten, verifizieren – in einem Durchlauf.
- **Aktuelles Upstream-Release**: ermittelt das neueste GitHub-Release von
  `smart-village-solutions/sva-studio` und nutzt das passende, anonym ziehbare
  GHCR-Image (`ghcr.io/smart-village-solutions/sva-studio:<commit-sha>`).
- **Kompletter Stack**: App, Instance-Provisioner, PostgreSQL 16, Redis 7,
  Keycloak 26.7.2 und Caddy 2 (HTTPS auf Port 443).
- **Automatisierte Keycloak-Einrichtung**: Plattform-Realm `sva-studio`,
  OIDC-Client, IAM-Service-Client mit Service-Account-Rollen,
  Provisioner-Client im Master-Realm, Plattform-Admin, Keycloak-Theme
  `sva-kern2` als JAR.
- **Sichere Defaults**: unprivilegierter CT, `nesting=1,keyctl=1`, onboot,
  zufällige Secrets (`.env` mit `0600`), App nur auf Loopback veröffentlicht,
  TLS-Terminierung über Caddy.
- **Betreibbar**: `--update`, `--status`, `--uninstall`, `--debug`,
  `--non-interactive`, systemd-Unit für Autostart, generierte
  `credentials.txt` im Container.
- **Getestet**: Mock-Harness (240 Checks) und realer Live-Test auf
  Proxmox VE 9.1.1 (ProxSmartHome).

## Ressourcen

| Ressource | Default | Empfehlung / Hinweis |
|---|---|---|
| vCPU | 2 | 4 bei vielen Tenants / langsamer Host-CPU |
| RAM | 4096 MB | 6144–8192 MB bei mehreren Tenants; Keycloak + Postgres + Node |
| Swap | 2048 MB | |
| Disk | 12 GB | Docker-Images + Daten; 16 GB für mehrere Tenants |
| Netzwerk | `vmbr0`, DHCP | statische IP per `--ip` + `--gateway` |
| Storage | automatisch: Thin-Pool mit Reserve, sonst `dir` | Reserve: 25 % der Poolgröße (min. 5 GB) bleibt frei |
| Ports | `443/tcp` (Root-/Tenant-UI), `8443/tcp` (Keycloak HTTPS) | App selbst nur `127.0.0.1:3000` im CT |
| Template | Debian 13 (Fallback 12), amd64 | |

## Voraussetzungen

- Proxmox VE 8.x/9.x, `root`-SSH auf den Host, `amd64`
- Internetzugang des Hosts (GitHub, GHCR, Quay, Docker Hub) und des CT
- Freier Storage mit genug Platz inkl. Reserve-Regel
- Für Tenant-Hosts: DNS-Eintrag oder `hosts`-Eintrag auf die CT-IP
  (z. B. `10.120.1.200 demo.sva.local`)

## Installation (One-Liner)

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)"
```

Mit Optionen (Beispiel: feste CT-ID, statische IP):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)" -- --id 126 --ip 10.120.1.200/24 --gateway 10.120.1.1
```

Nicht-interaktiv (Automation):

```bash
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)" -- --non-interactive --id 126
```

Nach der Installation gibt das Script alle URLs und Zugangsdaten aus und endet
mit einem hervorgehobenen **Schnell-Login-Block** (IP-Adresse, URL,
Benutzername, Passwort, Keycloak-Admin). Alle Zugangsdaten liegen zusätzlich
im Container unter `/opt/sva-studio/credentials.txt` (0600).

## Nach der Installation

1. **Root-UI** `https://<CT-IP>` öffnen (selbstsigniertes Zertifikat bestätigen)
   und mit dem **Studio-Admin** (`admin` / Passwort aus der Summary bzw.
   `credentials.txt`) anmelden.
2. **Admin ▸ Instanzen** → Instanz anlegen (Standard-ID `demo`,
   Realm-Modus **„neu“**, Tenant-Admin angeben). Keycloak-Realm, Client,
   Rollen und Tenant-Admin werden automatisch provisioniert.
3. Im Einrichtungs-Cockpit ggf. „Tenant-IAM-Rollen abgleichen“ ausführen und
   die Instanz **aktivieren**.
4. **Tenant-UI** `https://<instance>.<parent-domain>` z. B.
   `https://demo.sva.local` (DNS-/hosts-Eintrag auf die CT-IP) öffnen und mit
   dem Tenant-Admin anmelden.
5. Optional: SMTP-Passwort einmalig direkt in Keycloak unter
   `https://<CT-IP>:8443` (Realm `demo`) setzen.

## Optionen

| Option | Bedeutung |
|---|---|
| `--id, --ctid <ID>` | CT-ID (Default: nächste freie ID) |
| `--hostname <NAME>` | Hostname im CT (Default: `sva-studio`) |
| `--storage <NAME>` | Storage für rootfs (Default: automatisch) |
| `--rootfs, --disk <GB>` | Disk-Größe (Default: 12, min. 10) |
| `--cores <N>` | CPU-Kerne (Default: 2) |
| `--memory <MB>` | RAM (Default: 4096, min. 2048) |
| `--swap <MB>` | Swap (Default: 2048) |
| `--bridge <BR>` | Netzwerk-Bridge (Default: `vmbr0`) |
| `--ip <CIDR\|dhcp>` | IP-Adresse (Default: `dhcp`) |
| `--gateway <IP>` | Gateway (bei statischer IP) |
| `--password <PW>` | Root-Passwort im CT (Default: generiert) |
| `--privileged` | Privilegierten CT erstellen (nicht empfohlen) |
| `--port <PORT>` | App-Port intern (Default: 3000, nur Loopback) |
| `--keycloak-port <P>` | Keycloak-HTTPS-Port im LAN (Default: 8443) |
| `--instance-id <ID>` | Erlaubte Standard-Tenant-ID (Default: `demo`) |
| `--parent-domain <D>` | Tenant-Parent-Domain (Default: `sva.local`) |
| `--version <TAG>` | Upstream-Release-Tag (Default: neuestes Release) |
| `--update` | Vorhandene Installation aktualisieren |
| `--status` | Zustand, Health-Checks, Version und URLs anzeigen |
| `--uninstall` | Container + Daten löschen (braucht explizit `--yes`) |
| `--yes, -y` | Keine Rückfragen (nötig für `--uninstall`) |
| `--non-interactive` | Wie `--yes` für Install/Update (kein Konsens für Uninstall) |
| `--force` | Bestehende Installation ohne Rückfrage aktualisieren/fortsetzen |
| `--debug` | Vollständiger `bash -x`-Trace |
| `-h, --help` | Hilfe |

## Update, Status, Uninstall

```bash
# Update über denselben veröffentlichten One-Liner
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)" -- --update

# Status
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)" -- --status

# Deinstallieren (löscht Container und alle Daten – explizit mit --yes)
bash -c "$(wget --no-cache --no-cookies --header="Cache-Control: no-cache" -qLO - https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh)" -- --uninstall --id 126 --yes
```

OHNE `--id` werden die Aktionen per Hostname (`sva-studio`) erkannt, sofern
genau eine passende Installation existiert.

## Was der Installer anlegt

- LXC `sva-studio` (unprivileged, `nesting=1,keyctl=1`, `onboot: 1`)
- Docker CE + Compose-Plugin im CT
- `/opt/sva-studio/.env` (0600, generierte Secrets)
- `/opt/sva-studio/compose.yaml`:
  - `postgres` (PostgreSQL 16, `synchronous_commit=off`)
  - `redis` (Redis 7)
  - `keycloak` (Quay `26.7.2`, HTTPS auf 8443, lokaler Cache, Theme-JAR)
  - `app` (GHCR-Image, Loopback 3000, Healthchecks, Trusted Proxy Headers)
  - `provisioner` (GHCR-Image, interner Provisioner)
  - `caddy` (TLS-Terminierung auf 443, selbstsignierte CA + Server-Zertifikat)
  - `migrate` / `bootstrap` als Job-Profile
- `/opt/sva-studio/ensure-keycloak-db.sql` (Keycloak-DB/Rolle idempotent)
- `/opt/sva-studio/keycloak-bootstrap.sh` (Realm, Clients, Rollen, Admin, Warmup)
- `/opt/sva-studio/keycloak-themes/sva-kern2.jar` (Upstream-Theme)
- `/opt/sva-studio/credentials.txt` (0600)
- `/etc/systemd/system/sva-studio.service` (oneshot, Autostart über Docker Compose)

## Sicherheit

- Es werden **keine Secrets im Repo** gespeichert; alle Passwörter/Keys werden
  bei der Installation zufällig erzeugt und nur im CT abgelegt.
- Keycloak und Root-/Tenant-UI laufen nur über HTTPS. Das Zertifikat ist
  selbstsigniert (CA + Server-Zertifikat unter `/opt/sva-studio/tls`).
- Die App ist im CT nur an `127.0.0.1:3000` gebunden; nach außen sind nur
  Caddy (443) und Keycloak (8443) erreichbar.
- Firewall: nur `443/tcp` und `8443/tcp` benötigen LAN-Zugriff (z. B. aus dem
  eigenen Netz; kein öffentliches Internet ohne Reverse-Proxy/DNS).
- Passwörter in der Installations-Summary werden einmal angezeigt; danach in
  `credentials.txt` (0600) bzw. im Passwort-Manager ablegen.
- Backup: `vzdump`/Proxmox-Backup des CT; Daten liegen in Docker-Volumes unter
  `/opt/sva-studio` (Postgres/Keycloak/Redis-Volumes).

## Fallen & Hinweise

- **Zertifikatswarnung**: Browser zeigen für `https://<CT-IP>` und
  `https://<instance>.<domain>` eine Warnung (selbstsigniert). Zertifikat
  akzeptieren oder eigene CA/Zertifikate in `/opt/sva-studio/tls` einspielen.
- **Tenant-DNS**: Tenant-Hosts wie `demo.sva.local` müssen auf die CT-IP
  zeigen (DNS-Eintrag oder `hosts`-Datei: `10.120.1.200 demo.sva.local`).
  Wildcard-Dienste wie `*.nip.io` funktionieren in manchen Netzen nicht.
- **Erste Einrichtung**: Die Instanzverwaltung im Root-UI kann beim ersten
  Aufruf einige Sekunden brauchen (Keycloak-Admin-Calls). Auf stark
  ausgelasteten Hosts kann ein 15-s-Proxy-Timeout auftreten – Seite neu laden
  und Aktion erneut ausführen.
- **Keycloak-Kaltstart**: Der erste Start/Realm-Anlage dauert auf langsamen
  Hosts; der Installer wartet und wärmt Keycloak auf. Auf stark ausgelasteten
  Hosts (hoher I/O-Wait) kann die erste Realm-Anlage das fest im
  Upstream-Admin-Client verdrahtete 5-s-Zeitlimit reißen. Dann den
  Provisioning-Lauf nach kurzer Wartezeit erneut ausführen; ggf. den dabei
  entstandenen Teil-Realm `demo` in Keycloak löschen.
- **SMTP**: Das SMTP-Passwort muss für neue Realms einmalig manuell in Keycloak
  gesetzt werden.
- **Optionale Integrationen**: ClamAV, Meilisearch, S3, Mainserver, SSF und BUS
  sind nicht vorkonfiguriert; der Stack läuft im Profil `studio`.
- **Kein Multi-Node/HA**: Ein Keycloak, ein Postgres, ein Redis – für Demo/
  Kleinstbetrieb gedacht.

## Mock-Harness

```bash
bash harness/run.sh
```

Testet den Installer gegen gemockte Proxmox-Befehle (`pct`, `pvesm`, `pveam`,
`pvesh`, `curl`, `git`, `qm`) inkl. Validierung, Storage-Auswahl,
Template-Wahl, Container-Erstellung, Compose-/Env-/Bootstrap-Inhalten,
Update, Status, Uninstall, Fehlerpfaden und Fallbacks.

Aktuell: **240/240 Checks grün**.

Für den Mobile-Check der Live-Instanz (Playwright, Breiten 320–430 px):

```bash
python3 harness/ui_check.py --base https://<CT-IP> --shots --out /tmp/sva-ui-check
```

## Live-Test

**Real auf Proxmox VE 9.1.1 getestet (2026-12-22, ProxSmartHome 10.120.1.11):**

- **Getesteter Installer-Stand:** Commit `0c4e07d` (Summary mit Schnell-Login-Block),
  README `e3b25ea`; `install/sva-studio.sh` SHA-256
  `530d335d08c0a5818c59606cfcd1c60939ddf1e18480e07c3b7772eff73f85ed`.
  Raw-URL `https://raw.githubusercontent.com/HatchetMan111/SvaStudioServer/main/install/sva-studio.sh`
  → HTTP `200`, SHA-256 identisch mit der lokalen Datei.
- **Frischer Install über den veröffentlichten One-Liner**
  (`-- --non-interactive --id 126`, Log `/root/sva-studio-install-2026-12-22.log`):
  **Exit 0**. Aufgelöstes Upstream-Release: **`studio-v1.10.0`**
  (Image-Tag `c7d4d2c0577043dcc03e51c96a4df5c72fdf3472`); alle
  Verifikationschecks grün (`systemd-Unit sva-studio.service aktiv`,
  `/health/live` 200, `/health/ready` 200, Keycloak 200, Root-UI 200).
  Die Ausgabe endet mit dem **Schnell-Login-Block** (IP-Adresse, URL,
  Benutzername, Passwort, Keycloak-Admin, Root-PW des CT).
- **CT:** `126 sva-studio` @ `10.120.1.169`, `unprivileged: 1`, `onboot: 1`,
  `features: nesting=1,keyctl=1`, `rootfs: local:126/vm-126-disk-0.raw,size=12G`
  (Storage `local`; `local-lvm` erfüllte die 25-%-Reserve nicht, daher
  Auto-Fallback auf `dir`), 2 vCPU, 4096 MB RAM, 12 GB Disk.
- **Dienste:** `systemctl is-active sva-studio.service` = `active`;
  `docker compose ps`: app (healthy), postgres (healthy), redis (healthy),
  keycloak (healthy), provisioner, caddy.
- **Erreichbarkeit vom Arbeitsplatz:** `https://10.120.1.169/health/live` 200,
  `/health/ready` 200, Root-UI `/` 200, Keycloak-Discovery 200 (jeweils per
  `curl` vom Zorin-Rechner). Root-Login als Studio-Admin über Playwright
  erfolgreich (Realm `sva-studio`, Theme `sva-kern2`, Admin-Seite
  `/admin/instances` lädt).
- **UI-Mobile-Check** (`harness/ui_check.py` gegen `https://10.120.1.169/auth/login`):
  **6/6 Breiten OK** bei 320/360/375/390/414/430 px – `scrollWidth == innerWidth`
  (kein horizontaler Overflow), Eingabefelder `username`/`password` mit
  `font-size: 16px`; Screenshots unter `/tmp/sva-qa/mobile-169/mobile-*.png`.
- **Tenant-Demo:** Instanz `demo` („Demo Kommune“, Realm-Modus `neu`,
  Tenant-Admin `tenantadmin`) im Root-UI-Kontext angelegt; Keycloak-Plan
  bestätigt, Provisioning ausgeführt (Realm `demo`, Client `sva-studio-login`,
  Redirect `https://demo.sva.local/auth/callback`), Tenant-IAM-Rollen
  abgeglichen, Access-Probe `ready`, Instanz **aktiviert**
  (`status=active`, `realm_mode=existing`) – auf `studio-v1.10.0` im ersten
  Lauf erfolgreich. Auf stark ausgelasteten Hosts kann die erste Realm-Anlage
  in den Upstream-Timeout von 5 s laufen (siehe Fallen).
- **Tenant-Login:** `https://demo.sva.local` (Host-Resolver auf `10.120.1.169`)
  mit `tenantadmin` → Titel „Übersicht | SVA Studio“, Branding „Demo Kommune“,
  Benutzer „Demo Admin“, kein Ladezustand, 0 HTTP-Fehler.
- **Reboot-Test:** `pct reboot 126` → `sva-studio.service` aktiv, volle
  Bereitschaft (`/health/live`, `/health/ready`, Keycloak) nach **21 s**; IP
  unverändert `10.120.1.169`, `onboot: 1`, Tenant-UI 200, Instanz `demo`
  weiter `active`.
- **Update-Test über denselben veröffentlichten One-Liner** (`-- --update`,
  Log `/root/sva-studio-update-2026-12-22.log`): **Exit 0**;
  `studio-v1.10.0 → studio-v1.10.0`; alle Verifikationschecks grün;
  `/opt/sva-studio/.env`-SHA-256 vor/nach identisch (`85b76d76…`); Instanz,
  Realm und Daten erhalten; Tenant-Login danach erneut erfolgreich; Ausgabe
  endet mit dem Schnell-Login-Block.
- **Status-Test über denselben veröffentlichten One-Liner** (`-- --status`,
  ohne `--id`, Log `/root/sva-studio-status-2026-12-22.log`): **Exit 0**;
  CT 126 running, Release `studio-v1.10.0`, Image-Tag `c7d4d2c…`,
  systemd aktiv, `/health/live` 200, `/health/ready` 200, Keycloak 200;
  CT-Disk 4.3G/12G (39 %).
- **Uninstall-Test:** Der frühere Entwicklungs-Test-CT 126 wurde über den
  veröffentlichten One-Liner mit `-- --uninstall --id 126 --yes` entfernt
  (**Exit 0**). Am 2026-12-22 wurde CT 126 auf dem Host extern per
  `vzdestroy:126` entfernt (Host-Aufräumen) und anschließend über denselben
  One-Liner frisch neu installiert – daher die neue IP `10.120.1.169`.
  Fremde CTs/VMs wurden nicht verändert.
- **Mock-Harness:** `bash harness/run.sh` → **240/240 Checks grün**
  (Validierung, Storage-/Template-Wahl, `pct create`-Argumente,
  Compose-/Env-/Bootstrap-Inhalte, Update, Status, Uninstall, Fehlerpfade,
  DNS-/GitHub-/GHCR-Fallbacks, Schnell-Login-Block am Ende).

## Lizenz

Installer und Harness: MIT (siehe [LICENSE](LICENSE)).
Upstream SVA Studio: EUPL-1.2 (`smart-village-solutions/sva-studio`).
