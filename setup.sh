#!/usr/bin/env bash
echo ""
SCRIPT_NAME=zzfirewall

## bash-fx
if [ -z $(command -v curl) ]; then sudo apt update && sudo apt install curl -y; fi
curl -s https://raw.githubusercontent.com/TurboLabIt/bash-fx/master/setup.sh | sudo bash
source /usr/local/turbolab.it/bash-fx/bash-fx.sh
## bash-fx is ready

sudo bash /usr/local/turbolab.it/bash-fx/setup/start.sh ${SCRIPT_NAME}
fxLinkBin ${INSTALL_DIR}${SCRIPT_NAME}.sh
fxLinkBin ${INSTALL_DIR}${SCRIPT_NAME}-reset.sh
fxLinkBin ${INSTALL_DIR}whitelister/whitelister.sh ${SCRIPT_NAME}-whitelist-update


## a "minimized" Ubuntu ships without iptables and cron: the reset below can't run without the former,
## and without the latter nothing re-applies the rules after a reboot
if [ -z "$(command -v iptables)" ] || [ -z "$(command -v ipset)" ] || [ -z "$(command -v cron)" ]; then

  fxTitle "📦 Installing the required packages..."
  fxAptUpdate
  sudo apt install iptables ipset cron -y
fi


if [ ! -f "/etc/cron.d/zzfirewall" ]; then
  cp "${INSTALL_DIR}cron/cron" "/etc/cron.d/zzfirewall"
fi


if [ -d "/etc/letsencrypt/renewal-hooks/" ]; then

  ## certbot creates pre/ and post/ on its first run, while webstackup letsencrypt-install.sh
  ## only creates deploy/: a new server gets the firewall before any certbot run
  mkdir -p "/etc/letsencrypt/renewal-hooks/pre/" "/etc/letsencrypt/renewal-hooks/post/"
  fxLink "${INSTALL_DIR}hooks/lets-encrypt-web-01-pre.sh" "/etc/letsencrypt/renewal-hooks/pre/zzfirewall-web-open.sh"
  fxLink "${INSTALL_DIR}hooks/lets-encrypt-web-90-post.sh" "/etc/letsencrypt/renewal-hooks/post/zzfirewall-web-close.sh"
fi


## maintainer stuff
if [ "$(hostname)" = "zzfirewall-maintainer" ]; then
  fxLinkBin ${INSTALL_DIR}generators/generate-lists.sh ${SCRIPT_NAME}-generate
  ## the cron line logs in there: if the directory is missing, cron doesn't even start the command
  mkdir -p "/var/log/turbolab.it/"
  cp "${INSTALL_DIR}generators/cron-maintainer" "/etc/cron.d/zzfirewall_maintainer"
fi


## factory-reset iptables only if zzfirewall isn't active yet
if ! sudo iptables -w -nL ZZFIREWALL >/dev/null 2>&1; then
  sudo bash ${INSTALL_DIR}${SCRIPT_NAME}-reset.sh
fi


sudo bash /usr/local/turbolab.it/bash-fx/setup/the-end.sh ${SCRIPT_NAME}
