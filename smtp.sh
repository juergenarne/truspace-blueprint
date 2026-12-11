#!/usr/bin/env bash
#
# Richtet den E-Mail-Versand (SMTP) für eine bestehende TruSpace-Installation ein.
#
#   sudo ./smtp.sh
#   sudo SMTP_SKIP_TEST=1 ./smtp.sh     # ohne Testmail (z.B. wenn curl mit dem Server nicht klarkommt)
#
# Fragt die Zugangsdaten ab, schickt zuerst eine Testmail und schreibt die Werte
# erst in die .env, wenn diese durchgeht. Danach wird das Backend neu gestartet.
# Mehrfach ausführen ist ungefährlich (z.B. für ein neues Passwort).
#
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/opt/truspace}"
ENV_FILE="$INSTALL_DIR/.env"

die()  { printf '\033[1;31m ✗ \033[0m %s\n' "$*" >&2; exit 1; }
ok()   { printf '\033[1;32m ✓ \033[0m %s\n' "$*"; }
info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m ! \033[0m %s\n' "$*"; }

[[ $EUID -eq 0 ]] || die "Bitte mit sudo ausführen."
[[ -f "$ENV_FILE" && -x "$INSTALL_DIR/tsc" ]] || die "Keine Installation unter $INSTALL_DIR gefunden (erst install.sh ausführen)."
command -v curl >/dev/null || die "curl fehlt."

current() { grep -E "^$1=" "$ENV_FILE" | head -1 | cut -d= -f2- | sed -E "s/^['\"]//; s/['\"]\s*(#.*)?$//; s/\s+#.*$//"; }

ask() {  # ask VAR "Frage" "Vorgabe"
  local __var="$1" __q="$2" __def="${3:-}" __in
  if [[ -n "$__def" ]]; then read -r -p "$__q [$__def]: " __in; else read -r -p "$__q: " __in; fi
  printf -v "$__var" '%s' "${__in:-$__def}"
}

set_env() {
  KEY="$1" VAL="$2" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; done = 0 }
    index($0, k "=") == 1 { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$ENV_FILE" > "$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
}

#------------------------------------------------------------------------------
echo "SMTP-Einrichtung für TruSpace ($(current FRONTEND_URL))"
echo "Die Werte bekommst du von deinem Mail-Anbieter. ENTER übernimmt die Vorgabe in [Klammern]."
echo

old_host="$(current SMTP_HOST)"; [[ "$old_host" == "host.docker.internal" ]] && old_host=""
ask SMTP_HOST "SMTP-Server (z.B. smtp.deinanbieter.de)" "$old_host"
[[ -n "$SMTP_HOST" ]] || die "SMTP-Server darf nicht leer sein."

ask SMTP_PORT "Port (587 = STARTTLS, 465 = SSL)" "$(current SMTP_PORT || true)"
[[ "$SMTP_PORT" =~ ^[0-9]+$ ]] || die "Port muss eine Zahl sein."

ask SMTP_USER "Benutzername (meist die E-Mail-Adresse)" "$(current SMTP_USER)"

read -r -s -p "Passwort (Eingabe unsichtbar, ENTER = bisheriges behalten): " SMTP_PASSWORD; echo
[[ -z "$SMTP_PASSWORD" ]] && SMTP_PASSWORD="$(current SMTP_PASSWORD)"
[[ -n "$SMTP_PASSWORD" ]] || die "Passwort darf nicht leer sein."
[[ "$SMTP_PASSWORD" != *"'"* ]] || die "Passwörter mit einfachem Anführungszeichen (') werden nicht unterstützt."

ask FROM_ADDR "Absenderadresse (muss zum Postfach passen)" "$SMTP_USER"
[[ "$FROM_ADDR" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "'$FROM_ADDR' ist keine gültige Adresse."
ask FROM_NAME "Absendername" "TruSpace"

if [[ "$SMTP_PORT" == "465" ]]; then
  SMTP_SSL=true;  SMTP_TLS=false; CURL_URL="smtps://$SMTP_HOST:$SMTP_PORT/${FROM_ADDR#*@}"; CURL_TLS=()
else
  SMTP_SSL=false; SMTP_TLS=true;  CURL_URL="smtp://$SMTP_HOST:$SMTP_PORT/${FROM_ADDR#*@}";  CURL_TLS=(--ssl-reqd)
fi
echo "    → Verschlüsselung: $([[ $SMTP_SSL == true ]] && echo "SSL ab Verbindungsbeginn" || echo "STARTTLS")"

#------------------------------------------------------------------------------
echo
ask TEST_TO "Testmail senden an" "$FROM_ADDR"

info "Sende Testmail über $SMTP_HOST:$SMTP_PORT"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/mail.txt" <<EOF
From: $FROM_NAME <$FROM_ADDR>
To: <$TEST_TO>
Subject: TruSpace SMTP-Test
Date: $(LC_ALL=C date -R)
Content-Type: text/plain; charset=utf-8

Wenn du das liest, kann TruSpace E-Mails verschicken.
EOF
esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
printf 'user = "%s:%s"\n' "$(esc "$SMTP_USER")" "$(esc "$SMTP_PASSWORD")" > "$tmp/curl.cfg"

send_test() {
  curl --crlf --max-time 30 "${CURL_TLS[@]}" --url "$CURL_URL" -K "$tmp/curl.cfg" \
       --mail-from "$FROM_ADDR" --mail-rcpt "$TEST_TO" -T "$tmp/mail.txt" "$@"
}

if [[ "${SMTP_SKIP_TEST:-0}" == "1" ]]; then
  warn "Testmail übersprungen (SMTP_SKIP_TEST=1)"
elif send_test -sS 2>"$tmp/err.txt"; then
  ok "Testmail wurde vom Server angenommen (Posteingang/Spam von $TEST_TO prüfen)"
else
  cat "$tmp/err.txt" >&2
  echo
  warn "Gespräch mit dem Mailserver (Zugangsdaten ausgeblendet):"
  echo "------------------------------------------------------------"
  # '>' = was wir senden, '<' = was der Server antwortet. AUTH-Daten (Base64) werden entfernt.
  send_test -v -s 2>&1 >/dev/null \
    | grep -E '^[<>*] ' \
    | grep -vE '^\* (TLSv|ALPN|  )' \
    | sed -E 's/^> AUTH ([A-Z0-9-]+).*/> AUTH \1 [entfernt]/; /^> (STARTTLS|QUIT|DATA)\s*$/!s/^> [A-Za-z0-9+\/=]{8,}\s*$/> [entfernt]/' \
    || true
  echo "------------------------------------------------------------"
  die "Testmail fehlgeschlagen – .env wurde NICHT geändert."
fi

#------------------------------------------------------------------------------
echo
REG_INACTIVE="$(current REGISTER_USERS_AS_INACTIVE)"
read -r -p "Neue Konten erst nach E-Mail-Bestätigung freischalten? (j/n) [$([[ $REG_INACTIVE == true ]] && echo j || echo n)]: " a
case "${a:-}" in j|J|y|Y) REG_INACTIVE=true ;; n|N) REG_INACTIVE=false ;; esac

ask RESTRICT "Registrierung nur für diese Domains erlauben (kommagetrennt, leer = alle)" "$(current RESTRICTED_EMAIL_DOMAINS)"

#------------------------------------------------------------------------------
cp -p "$ENV_FILE" "$ENV_FILE.bak-$(date +%Y%m%d-%H%M%S)"
set_env SMTP_HOST     "$SMTP_HOST"
set_env SMTP_PORT     "$SMTP_PORT"
set_env SMTP_SSL      "$SMTP_SSL"
set_env SMTP_TLS      "$SMTP_TLS"
set_env SMTP_USER     "$SMTP_USER"
set_env SMTP_PASSWORD "'$SMTP_PASSWORD'"
set_env EMAIL_SENDER  "\"$FROM_NAME <$FROM_ADDR>\""
set_env REGISTER_USERS_AS_INACTIVE "$REG_INACTIVE"
set_env RESTRICTED_EMAIL_DOMAINS   "$RESTRICT"
ok "Werte in $ENV_FILE geschrieben (Sicherung daneben)"

info "Starte Backend neu"
"$INSTALL_DIR/tsc" up -d backend
ok "Fertig. Test im Browser: „Passwort vergessen“ auf $(current FRONTEND_URL)"
echo "    Log mitlesen: sudo $INSTALL_DIR/tsc logs -f backend | grep -i -E 'mail|smtp'"
