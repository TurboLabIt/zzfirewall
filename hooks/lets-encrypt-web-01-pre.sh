#!/usr/bin/env bash
echo ""

SCRIPT_NAME=zzfirewall
source "/usr/local/turbolab.it/bash-fx/bash-fx.sh"
fxHeader "🪝 zzfirewall + certbot: 01-pre hook"
source "${SCRIPT_DIR}lets-encrypt-web.sh"


fxTitle "🔍 Checking how the certificates are renewed..."
## "certbot renew" only: a brand-new certificate (certbot certonly) runs this hook too, but it's not in renewal/ yet
CERTBOT_IS_RENEW=0
ANCESTOR_PID=$PPID
while [ "${ANCESTOR_PID:-0}" -gt 1 ]; do

  if tr '\0' '\n' < "/proc/${ANCESTOR_PID}/cmdline" | grep -qx renew; then
    CERTBOT_IS_RENEW=1
    break
  fi

  ANCESTOR_PID=$(awk '/^PPid:/ {print $2}' "/proc/${ANCESTOR_PID}/status")
done

## the certificates NOT renewed via DNS
CERTBOT_WEB_RENEWALS=$(grep -sLE '^(pref_challs = dns-01,?|authenticator = dns-.+)$' /etc/letsencrypt/renewal/*.conf)

if [ "${CERTBOT_IS_RENEW}" = 1 ] && [ -z "${CERTBOT_WEB_RENEWALS}" ]; then

  fxOK "They are all renewed via DNS: no need to open HTTP(s)"
  fxEndFooter
  exit
fi

fxInfo "HTTP(s) required"


fxTitle "Temporary allow HTTP(s) from all..."
iptables -I "${IPTABLES_COMMAND_ARGUMENTS[@]}"


fxTitle "🧱🧱🧱 FINAL FIREWALL STATUS 🧱🧱🧱"
iptables -nL


fxEndFooter
