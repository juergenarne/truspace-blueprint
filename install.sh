#!/usr/bin/env bash
#
# TruSpace – Installation/Update auf einem Ubuntu-Server mit vorhandenem Docker + nginx
#
#   sudo ./install.sh truspace.example.de            # Erstinstallation oder Update
#   sudo OLLAMA_MODEL=gemma3:4b ./install.sh ...     # anderes KI-Modell (nur bei Erstinstallation)
#
# Was das Skript macht:
#   1. Vorab-Checks (root, Docker, Compose, Ports, Container-Namen)
#   2. Systembenutzer "truspace" anlegen, Repo nach /opt/truspace klonen bzw. aktualisieren
#   3. .env mit Produktionswerten und frisch erzeugten Secrets schreiben (nur beim ersten Mal)
#   4. Compose-Override schreiben: alle Ports nur auf 127.0.0.1, Neustart nach Reboot
#   5. Images ziehen und Container starten (fertige Images, kein Dev-Build)
#   6. nginx-Site für die Domain anlegen und Zertifikat per Certbot holen
#
# Erneut ausführen = Update (git pull, docker compose pull, up -d). .env bleibt unangetastet.
#
set -euo pipefail

DOMAIN="${1:-}"
INSTALL_DIR="${INSTALL_DIR:-/opt/truspace}"
REPO_URL="${REPO_URL:-https://github.com/openkfw/TruSpace.git}"
REPO_REF="${REPO_REF:-main}"
OLLAMA_MODEL="${OLLAMA_MODEL:-gemma3:1b}"
SVC_USER="truspace"
PROJECT="truspace"
OVERRIDE_FILE="docker-compose.blueprint.yml"

c_info()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
c_ok()    { printf '\033[1;32m ✓ \033[0m %s\n' "$*"; }
c_warn()  { printf '\033[1;33m ! \033[0m %s\n' "$*"; }
die()     { printf '\033[1;31m ✗ \033[0m %s\n' "$*" >&2; exit 1; }

#------------------------------------------------------------------------------
# 1. Vorab-Checks
#------------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Bitte mit sudo ausführen."
[[ -n "$DOMAIN" ]] || die "Aufruf: sudo $0 <subdomain>   z.B. sudo $0 truspace.example.de"
[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "'$DOMAIN' sieht nicht nach einem Hostnamen aus."

command -v docker >/dev/null || die "Docker fehlt."
docker compose version >/dev/null 2>&1 || die "docker compose (v2) fehlt."
command -v git  >/dev/null || die "git fehlt (apt install git)."
command -v curl >/dev/null || die "curl fehlt (apt install curl)."
command -v openssl >/dev/null || die "openssl fehlt."

# '!override' in Compose-Dateien braucht Compose >= 2.24
compose_ver="$(docker compose version --short | sed 's/^v//; s/[+-].*//')"
if [[ "$(printf '%s\n' 2.24.0 "$compose_ver" | sort -V | head -1)" != "2.24.0" ]]; then
  die "docker compose $compose_ver ist zu alt, mindestens 2.24 nötig."
fi

# Läuft unser Projekt schon? Dann sind belegte Ports/Namen unsere eigenen.
ALREADY_RUNNING=false
if [[ -n "$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT")" ]]; then
  ALREADY_RUNNING=true
fi

# TruSpace setzt feste Containernamen – dürfen nicht von anderen Projekten belegt sein
for name in ipfs0 cluster0 truspace-backend truspace-frontend; do
  if docker inspect "$name" >/dev/null 2>&1; then
    owner="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "$name" 2>/dev/null || true)"
    [[ "$owner" == "$PROJECT" ]] || die "Container '$name' existiert bereits (Projekt: '${owner:-keins}'). Bitte erst klären."
  fi
done

# Ports, die wir auf 127.0.0.1 belegen
PORTS=(3000 8000 3333 4001 5001 9094 9096 9097)
if [[ "$ALREADY_RUNNING" == false ]]; then
  for p in "${PORTS[@]}"; do
    if ss -Htln "sport = :$p" | grep -q .; then
      die "Port $p ist schon belegt: $(ss -Htlnp "sport = :$p" | head -1)"
    fi
  done
  c_ok "Benötigte Ports sind frei: ${PORTS[*]}"
fi

#------------------------------------------------------------------------------
# 2. Benutzer + Repo
#------------------------------------------------------------------------------
if ! id "$SVC_USER" >/dev/null 2>&1; then
  c_info "Lege Systembenutzer '$SVC_USER' an"
  useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin "$SVC_USER"
fi
SVC_UID="$(id -u "$SVC_USER")"
SVC_GID="$(id -g "$SVC_USER")"

if [[ -d "$INSTALL_DIR/.git" ]]; then
  c_info "Aktualisiere Repo in $INSTALL_DIR ($REPO_REF)"
  git -C "$INSTALL_DIR" fetch --depth 1 origin "$REPO_REF"
  git -C "$INSTALL_DIR" checkout -q -B "$REPO_REF" FETCH_HEAD
else
  [[ ! -e "$INSTALL_DIR" || -z "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]] \
    || die "$INSTALL_DIR existiert und ist kein TruSpace-Repo."
  c_info "Klone TruSpace nach $INSTALL_DIR"
  git clone --depth 1 --branch "$REPO_REF" "$REPO_URL" "$INSTALL_DIR"
fi
cd "$INSTALL_DIR"

#------------------------------------------------------------------------------
# 3. .env (nur bei Erstinstallation)
#------------------------------------------------------------------------------
ENV_FILE="$INSTALL_DIR/.env"
CREDS_FILE="$INSTALL_DIR/ZUGANGSDATEN.txt"

set_env() {  # set_env KEY VALUE  – ersetzt die Zeile KEY=... oder hängt sie an
  KEY="$1" VAL="$2" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; done = 0 }
    index($0, k "=") == 1 { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$ENV_FILE" > "$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
}

if [[ ! -f "$ENV_FILE" ]]; then
  c_info "Erzeuge .env mit Produktionswerten und neuen Secrets"
  cp .env.example "$ENV_FILE"

  MASTER_PASSWORD="$(openssl rand -hex 16)"
  WEBUI_ADMIN_PASSWORD="$(openssl rand -hex 16)"
  URL="https://$DOMAIN"

  set_env NODE_ENV                 production
  set_env LOG_LEVEL                INFO
  set_env BUILD_OR_PULL_IMAGES     pull
  set_env VERSION_WEBUI            0.10.2-ollama
  set_env OLLAMA_MODEL             "$OLLAMA_MODEL"
  set_env JWT_SECRET               "$(openssl rand -hex 64)"
  set_env MASTER_PASSWORD          "$MASTER_PASSWORD"
  set_env WEBUI_SECRET_KEY         "$(openssl rand -hex 32)"
  set_env ADMIN_USER_EMAIL         "admin@$DOMAIN"
  set_env ADMIN_USER_PASSWORD      "$WEBUI_ADMIN_PASSWORD"
  set_env FRONTEND_URL             "$URL"
  set_env NEXT_PUBLIC_API_URL      "$URL/api"
  set_env CORS_ORIGIN              "$URL"
  set_env OI_CORS_ALLOW_ORIGIN     "\"$URL\""
  set_env RATE_LIMIT_PER_MINUTE    60
  set_env START_PRIVATE_NETWORK    true
  set_env REGISTER_USERS_AS_INACTIVE false   # ohne SMTP sonst keine Aktivierung möglich
  set_env EMAIL_SENDER             "\"TruSpace <truspace@$DOMAIN>\""
  set_env SMTP_HOST                ""
  set_env SMTP_PORT                587
  chmod 600 "$ENV_FILE"

  umask 077
  cat > "$CREDS_FILE" <<EOF
TruSpace – erzeugt am $(date -Iseconds)

URL:                     $URL
Master-Passwort:         $MASTER_PASSWORD
Open-WebUI-Admin:        admin@$DOMAIN / $WEBUI_ADMIN_PASSWORD
  (Open WebUI nur per SSH-Tunnel: ssh -L 3333:127.0.0.1:3333 <server>, dann http://localhost:3333)

Alle Secrets stehen in $ENV_FILE.
Diese Datei in einen Passwort-Manager übertragen und danach löschen.
EOF
  umask 022
  c_ok ".env geschrieben, Zugangsdaten in $CREDS_FILE"
else
  c_ok "Vorhandene .env wird weiterverwendet"
fi

# Werte für Compose-Interpolation
set -a; source "$ENV_FILE"; set +a
export LUID="$SVC_UID" LGID="$SVC_GID"
export TRUSPACE_VERSION="$(cat VERSION 2>/dev/null || echo unknown)"

#------------------------------------------------------------------------------
# 4. Compose-Override: nur localhost, Neustart nach Reboot
#------------------------------------------------------------------------------
c_info "Schreibe $OVERRIDE_FILE"
cat > "$OVERRIDE_FILE" <<'EOF'
# Erzeugt von install.sh (truspace-blueprint) – wird bei jedem Lauf überschrieben.
# Upstream veröffentlicht alle Ports auf 0.0.0.0; Docker umgeht dabei ufw/iptables-Regeln.
# Hier: alles nur auf 127.0.0.1, IPFS-Gateway gar nicht (nur intern genutzt, 8080 ist belegt).
services:
  backend:
    # Upstream-Image ist defekt (sqlite3 braucht glibc 2.38, Migrationen scheitern unter
    # Node 22.23) -> lokal gebaute Reparatur-Schicht aus ./blueprint-backend
    image: truspace-backend-blueprint:${VERSION_BACKEND:-latest}
    build:
      context: ./blueprint-backend
      args:
        BASE_IMAGE: kfwopensource/truspace-backend:${VERSION_BACKEND:-latest}
    restart: unless-stopped
    ports: !override
      - "127.0.0.1:${API_PORT}:${API_PORT}"
    environment:
      # Upstream-Compose reicht diese beiden nicht durch -> Backend nähme
      # MASTER_PASSWORD=Kennwort123 und FRONTEND_URL=http://localhost:3000
      MASTER_PASSWORD: ${MASTER_PASSWORD}
      FRONTEND_URL: ${FRONTEND_URL}
  frontend:
    restart: unless-stopped
    ports: !override
      - "127.0.0.1:${FRONTEND_PORT}:${FRONTEND_PORT}"
    volumes:
      # Upstream-Image enthält die Nutzungsbedingungen nicht (start.sh kopiert sie nur
      # vor einem lokalen Build hinein) -> Registrierungsseite: "Failed to fetch terms"
      - ./volumes/general/terms:/app/public/terms:ro
  ipfs0:
    ports: !override
      - "127.0.0.1:${SWARM_PORT}:${SWARM_PORT}"
      - "127.0.0.1:${IPFS_API_PORT}:${IPFS_API_PORT}"
  cluster0:
    ports: !override
      - "127.0.0.1:${OPEN_API_PORT}:${OPEN_API_PORT}"
      - "127.0.0.1:${PINNING_SERVICE_PORT}:${PINNING_SERVICE_PORT}"
      - "127.0.0.1:${CLUSTER_SWARM_PORT}:${CLUSTER_SWARM_PORT}"
  webui:
    restart: unless-stopped
    ports: !override
      - "127.0.0.1:${OPEN_WEBUI_PORT}:8080"
    environment:
      ENV: prod
      GLOBAL_LOG_LEVEL: INFO
EOF

# Reparatur-Schicht für das Backend-Image
mkdir -p blueprint-backend
cat > blueprint-backend/Dockerfile <<'EOF'
# Erzeugt von install.sh (truspace-blueprint): Reparatur-Schicht über dem offiziellen Backend-Image
#  1. sqlite3 passend zur glibc des Images neu kompilieren (Upstream-Binary braucht glibc 2.38)
#  2. DB-Migrationen aus dem kompilierten dist/ ausführen statt per ts-node
ARG BASE_IMAGE=kfwopensource/truspace-backend:latest
FROM ${BASE_IMAGE}
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 make g++ \
 && cd /app && npm rebuild sqlite3 --build-from-source \
 && node -e 'require("sqlite3")' \
 && apt-get purge -y python3 make g++ && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/* /root/.npm /root/.cache /tmp/*
COPY --chown=node:node blueprint-migrate.js /app/blueprint-migrate.js
RUN grep -q 'npx knex migrate:latest' /app/entrypoint.sh \
 && sed -i 's#npx knex migrate:latest#node /app/blueprint-migrate.js#' /app/entrypoint.sh
USER node
EOF
cat > blueprint-backend/blueprint-migrate.js <<'EOF'
// Erzeugt von install.sh (truspace-blueprint): führt die vorkompilierten DB-Migrationen aus dist/ aus.
// Grund: Node 22.23 lädt die .ts-Migrationen selbst (ohne ts-node) und scheitert an
// Importen ohne Dateiendung. Namen werden als *.ts gespeichert -> kompatibel zu Upstream.
const fs = require('fs');
const path = require('path');
const cfg = require('/app/dist/knexfile.js').default[process.env.NODE_ENV || 'production'];
const dir = '/app/dist/src/shared/db/migrations';
const files = fs.readdirSync(dir).filter((f) => f.endsWith('.js')).sort();

const knex = require('knex')({
  ...cfg,
  migrations: {
    migrationSource: {
      getMigrations: async () => files,
      getMigrationName: (f) => f.replace(/\.js$/, '.ts'),
      getMigration: async (f) => require(path.join(dir, f)),
    },
  },
});

knex.migrate
  .latest()
  .then(([batch, log]) => {
    console.log(log.length ? `Migrationen ausgeführt (Batch ${batch}): ${log.join(', ')}` : 'Datenbank ist aktuell');
    return knex.destroy();
  })
  .catch((err) => {
    console.error(err);
    process.exit(1);
  });
EOF

# Kleine Helfer-Datei, damit man später einfach "./tsc ps", "./tsc logs -f backend" usw. machen kann
cat > tsc <<EOF
#!/usr/bin/env bash
# docker compose mit den richtigen Dateien für diese TruSpace-Instanz
cd "$INSTALL_DIR"
export LUID=$SVC_UID LGID=$SVC_GID
exec docker compose -p $PROJECT --env-file .env \\
  -f docker-compose.yml -f docker-compose-frontend.yml -f docker-compose-ai.yml \\
  -f docker-compose.pull.yml -f $OVERRIDE_FILE "\$@"
EOF
chmod 755 tsc

#------------------------------------------------------------------------------
# 5. Volumes + Start
#------------------------------------------------------------------------------
c_info "Lege Volume-Verzeichnisse an"
mkdir -p volumes/{cluster0,clamav-scan,db,general,ipfs0,ollama,open-webui}
if [[ ! -d volumes/general/terms ]]; then
  mkdir -p volumes/general/terms
  cp frontend/default_terms/* volumes/general/terms/ 2>/dev/null || true
fi
chown -R "$SVC_UID:$SVC_GID" volumes/ipfs0 volumes/cluster0
# Backend läuft im Container als Benutzer "node" (UID/GID 1000) und muss in die DB schreiben
chown -R 1000:1000 volumes/db volumes/clamav-scan

c_info "Prüfe Compose-Konfiguration"
./tsc config -q

c_info "Ziehe Images (beim ersten Mal mehrere GB, dauert etwas)"
./tsc pull --ignore-buildable

c_info "Baue repariertes Backend-Image (sqlite3 wird kompiliert, ca. 1–3 Minuten)"
./tsc build --pull backend

c_info "Starte Container"
./tsc up -d --remove-orphans

c_info "Warte auf IPFS-API"
for _ in $(seq 1 60); do
  curl -sf -X POST "http://127.0.0.1:${IPFS_API_PORT}/api/v0/id" >/dev/null && break
  sleep 2
done
curl -sf -X POST "http://127.0.0.1:${IPFS_API_PORT}/api/v0/id" >/dev/null \
  && c_ok "IPFS läuft" || c_warn "IPFS antwortet nicht – siehe: ./tsc logs ipfs0"

c_info "Warte auf Frontend und Backend"
for _ in $(seq 1 90); do
  fe="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${FRONTEND_PORT}/" || true)"
  be="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${API_PORT}/api" || true)"
  [[ "$fe" != "000" && "$be" != "000" ]] && break
  sleep 2
done
[[ "$fe" != "000" ]] && c_ok "Frontend antwortet (HTTP $fe)" || c_warn "Frontend antwortet nicht – ./tsc logs frontend"
[[ "$be" != "000" ]] && c_ok "Backend antwortet (HTTP $be)"  || c_warn "Backend antwortet nicht – ./tsc logs backend"

#------------------------------------------------------------------------------
# 6. nginx + Zertifikat
#------------------------------------------------------------------------------
NGINX_SITE="/etc/nginx/sites-available/truspace-$DOMAIN.conf"
if systemctl is-active --quiet nginx && [[ -d /etc/nginx/sites-available ]]; then
  if [[ ! -f "$NGINX_SITE" ]]; then
    c_info "Lege nginx-Site $NGINX_SITE an"
    cat > "$NGINX_SITE" <<EOF
# TruSpace – erzeugt von install.sh. Certbot ergänzt den HTTPS-Teil.
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size 200m;     # Upload-Größe für Dokumente
    proxy_read_timeout   300s;     # KI-Auswertung kann dauern

    location /api/ {
        proxy_pass http://127.0.0.1:${API_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        "upgrade";
    }

    location / {
        proxy_pass http://127.0.0.1:${FRONTEND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        "upgrade";
    }
}
EOF
    ln -sf "$NGINX_SITE" "/etc/nginx/sites-enabled/truspace-$DOMAIN.conf"
    nginx -t || { rm -f "/etc/nginx/sites-enabled/truspace-$DOMAIN.conf"; die "nginx -t fehlgeschlagen, Site wieder deaktiviert."; }
    systemctl reload nginx
    c_ok "nginx neu geladen"

    if command -v certbot >/dev/null; then
      c_info "Hole Zertifikat für $DOMAIN"
      if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect --keep-until-expiring; then
        c_ok "HTTPS eingerichtet"
      else
        c_warn "Certbot fehlgeschlagen. Manuell: sudo certbot --nginx -d $DOMAIN"
      fi
    else
      c_warn "certbot nicht gefunden. Installieren (apt install certbot python3-certbot-nginx) und: sudo certbot --nginx -d $DOMAIN"
    fi
  else
    c_ok "nginx-Site existiert schon ($NGINX_SITE), lasse sie unverändert"
  fi
else
  c_warn "Kein lokaler nginx-Dienst erkannt. Im Reverse-Proxy eintragen:"
  echo "      $DOMAIN  /api/  ->  http://127.0.0.1:${API_PORT}"
  echo "      $DOMAIN  /      ->  http://127.0.0.1:${FRONTEND_PORT}"
fi

#------------------------------------------------------------------------------
echo
c_ok "Fertig: https://$DOMAIN"
[[ -f "$CREDS_FILE" ]] && echo "    Zugangsdaten: $CREDS_FILE"
echo "    Status:       $INSTALL_DIR/tsc ps"
echo "    Logs:         $INSTALL_DIR/tsc logs -f backend"
echo "    Das KI-Modell ($OLLAMA_MODEL) lädt beim ersten Start im Hintergrund nach."
