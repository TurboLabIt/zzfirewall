#!/usr/bin/env bash
echo ""

source "/usr/local/turbolab.it/bash-fx/bash-fx.sh"
fxHeader "🔥🧱 zzfirewall 🧱🔥"
rootCheck
fxConfigLoader

## exported so that PRE_DROP_SCRIPT can add its custom rules to the zzfirewall chain
export ZZFW_CHAIN=ZZFIREWALL

fxTitle "📦 Checking packages...."
if [ -z "$(command -v curl)" ] || [ -z "$(command -v iptables)" ] || [ -z "$(command -v ipset)" ]; then

  fxInfo "Installing packages..."
  fxAptUpdate
  apt install iptables ipset curl -y

else

  fxOK "iptables and ipset are already installed"
fi

fxTitle "🧹 Removing ufw, iptables-persistent..."
if dpkg -s ufw >/dev/null 2>&1 || dpkg -s iptables-persistent >/dev/null 2>&1; then
  apt purge ufw iptables-persistent -y
else
  fxInfo "Not installed, skipping"
fi


fxTitle "🧹 Clear the log file..."
LOG_DIR="/var/log/turbolab.it/"
mkdir -p "${LOG_DIR}"
IP_LOG_FILE=${LOG_DIR}zzfirewall.log
date +"%Y-%m-%d %T" > "${IP_LOG_FILE}"


fxTitle "📂 Creating a temp folder to download into..."
DOWNLOADED_LIST_DIR=/tmp/zzfirewall/
rm -rf $DOWNLOADED_LIST_DIR
mkdir -p $DOWNLOADED_LIST_DIR


## 📃 $1 index URL, $2 local fallback copy of the index, $3 file to build, $4 optional "all-or-nothing".
## The index holds one URL per line ("#" = comment): every listed list is downloaded and merged
## into $3. Keeping the URLs in a downloaded file, instead of hardcoded here, is what lets a
## source be added/removed fleet-wide: no box ever git-pulls this script after the setup (#3)
##
## 🟢 all-or-nothing: if even one source fails, $3 is left empty, so createIpSet keeps the live set as it is.
## The whitelist needs it: built from some of its sources it's a SHORTER whitelist, and whoever is in the
## missing one (Bingbot, Cloudflare...) gets blocked until the next run. A partial blocklist still blocks
##
## ⚠️ the index is DATA, never code: a source needing processing does not belong in it, or every
## box would run internet-fetched shell as root. Those live in generators/generate-lists.sh
function buildListFromIndex()
{
  local INDEX_URL="$1"
  local INDEX_FALLBACK_FULLPATH="$2"
  local OUTPUT_FULLPATH="$3"
  local ALL_OR_NOTHING="$4"

  local INDEX_FULLPATH=${DOWNLOADED_LIST_DIR}index-$(basename "${INDEX_FALLBACK_FULLPATH}")

  fxTitle "📃 Downloading the list index ${INDEX_URL} ..."
  ## -f: without it an HTTP error is a "success" and the error page is parsed as if it were a list
  curl -fLo "${INDEX_FULLPATH}" "${INDEX_URL}"

  if [ "$?" != 0 ] || [ ! -s "${INDEX_FULLPATH}" ]; then

    ## GitHub unreachable: the clone we are running from still knows a working set of sources
    fxWarning "⚠️ Index download failed, falling back to ##${INDEX_FALLBACK_FULLPATH}##"
    cp "${INDEX_FALLBACK_FULLPATH}" "${INDEX_FULLPATH}"
    fxExitOnNonZero "$?"
  fi

  : > "${OUTPUT_FULLPATH}"
  local LIST_URL
  local LIST_FULLPATH=${DOWNLOADED_LIST_DIR}index-item.txt
  local FAILED_SOURCES=0

  ## tr: the index is edited on GitHub, where a CRLF is one click away
  while read -r LIST_URL; do

    LIST_URL=$(echo "${LIST_URL}" | xargs)

    if [ -z "${LIST_URL}" ] || [ "${LIST_URL:0:1}" = "#" ]; then
      continue
    fi

    fxTitle "⏬ Appending ${LIST_URL} ..."
    ## downloaded aside and appended only once complete: a truncated transfer would otherwise
    ## leave a half-written entry in the list, and one invalid entry aborts the whole ipset restore
    curl -fL --compressed -o "${LIST_FULLPATH}" "${LIST_URL}"

    if [ "$?" != 0 ] || [ ! -s "${LIST_FULLPATH}" ]; then

      ## one dead source must not cost us the other ones (all-or-nothing aside, see below)
      fxWarning "⚠️ ##${LIST_URL}## download failed, skipping it"
      FAILED_SOURCES=$(( FAILED_SOURCES + 1 ))
      continue
    fi

    {
      echo ""
      echo "## ${LIST_URL}"
      cat "${LIST_FULLPATH}"
      echo ""

    } >> "${OUTPUT_FULLPATH}"

    fxOK "$(grep -cvE '^\s*(#|$)' "${LIST_FULLPATH}") entries"

  done < <(tr -d '\r' < "${INDEX_FULLPATH}")

  if [ "${ALL_OR_NOTHING}" = "all-or-nothing" ] && [ "${FAILED_SOURCES}" != 0 ]; then

    ## emptied, not deleted: createIpSet still creates the set (the rules need it after a reboot), then keeps it as it is
    fxWarning "⚠️ ${FAILED_SOURCES} source(s) of ##$(basename "${OUTPUT_FULLPATH}")## failed: all-or-nothing, the current set is kept"
    : > "${OUTPUT_FULLPATH}"

  elif [ ! -s "${OUTPUT_FULLPATH}" ]; then

    ## createIpSet keeps the running set as it is, so the box stays protected by the previous content
    fxWarning "⚠️ every source of ##$(basename "${OUTPUT_FULLPATH}")## failed!"
  fi
}


## 📄 $1 list URL, $2 file to build. After a failed download $2 is empty: createIpSet still creates the set (the rules
## need it after a reboot), then keeps it as it is. An error page (hence -f) or half a list would replace the live one
function downloadList()
{
  local LIST_URL="$1"
  local OUTPUT_FULLPATH="$2"

  if ! curl -fLo "${OUTPUT_FULLPATH}" "${LIST_URL}"; then

    fxWarning "⚠️ ##${LIST_URL}## download failed: the current set is kept"
    : > "${OUTPUT_FULLPATH}"
  fi
}


fxTitle "🤝 Disable nf_conntrack_tcp_loose"
## https://serverfault.com/a/1128235
if [ "${DISABLE_TCP_LOOSE_CONN}" != 0 ]; then
  ## the sysctl exists only once nf_conntrack is loaded. After a boot nothing has loaded it yet (the first conntrack
  ## rule below does, too late): the sysctl failed and the box ran with tcp_loose=1 until the next run.
  ## 2>/dev/null: a container can't load modules (the host's one is enough), a real failure still shows in the sysctl
  modprobe nf_conntrack 2>/dev/null
  sysctl -w net.netfilter.nf_conntrack_tcp_loose=0
else
  fxInfo "Disabled in config, skipping"
fi


## 🌐 the lists and the rules below are IPv4-only. ALLOW_IPV6=0 refuses every new incoming IPv6 connection instead,
## so that none of them can be walked around over IPv6, while outgoing IPv6 keeps working. It needs no list: it's
## built here, before the downloads, so the box is covered from the very start of the run
function zzfwIpv6()
{
  fxTitle "🌐 IPv6: incoming connections..."

  ## ipv6.disable=1 on the kernel command line: there's no ip6tables to talk to
  if [ ! -f /proc/net/if_inet6 ]; then

    fxInfo "IPv6 is disabled in the kernel, skipping"
    return 0
  fi

  fxIptablesCreateChainIfNotExists "$ZZFW_CHAIN" silent ipv6

  ip6tables -C INPUT -j "$ZZFW_CHAIN" -m comment --comment "(zzfw)" >/dev/null 2>&1
  if [ $? != 0 ]; then

    fxInfo "🔗 Hooking ${ZZFW_CHAIN} to the IPv6 INPUT"
    ip6tables -A INPUT -j "$ZZFW_CHAIN" -m comment --comment "(zzfw)"
  fi

  ## rebuilt on every run, like the IPv4 chain. ALLOW_IPV6=1 leaves it empty: IPv6 isn't filtered at all
  ip6tables -F "$ZZFW_CHAIN"

  if [ "${ALLOW_IPV6}" != 0 ]; then

    fxInfo "ALLOW_IPV6=1, IPv6 is not filtered"
    return 0
  fi

  MSG="🏡 Allow from loopback"
  echo "$MSG"
  ip6tables -A "$ZZFW_CHAIN" -i lo -j ACCEPT -m comment --comment "$MSG (zzfw)"

  ## no --ctdir REPLY, unlike IPv4: no incoming IPv6 connection is ever accepted below,
  ## so there's none to re-check against the blocklists
  MSG="📤 Allow EST,REL (our own outbound connections)"
  echo "$MSG"
  ip6tables -A "$ZZFW_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT -m comment --comment "$MSG (zzfw)"

  ## Neighbor Discovery (the IPv6 ARP: how the box reaches its own gateway) is ICMPv6,
  ## and conntrack doesn't track it: without this, outgoing IPv6 dies too
  MSG="🏓 Allow ICMPv6"
  echo "$MSG"
  ip6tables -A "$ZZFW_CHAIN" -p ipv6-icmp -j ACCEPT -m comment --comment "$MSG (zzfw)"

  ## refused, not dropped: a client trying IPv6 first (any name with an AAAA record) moves to IPv4 at once,
  ## where the real rules apply. A DROP leaves ssh, wget and most scripts hanging ~2 min before they try IPv4
  MSG="🚫 Refuse TCP (instant fallback to IPv4)"
  echo "$MSG"
  ip6tables -A "$ZZFW_CHAIN" -p tcp -j REJECT --reject-with tcp-reset -m comment --comment "$MSG (zzfw)"

  MSG="🛑 Drop everything else"
  echo "$MSG"
  ip6tables -A "$ZZFW_CHAIN" -j DROP -m comment --comment "$MSG (zzfw)"
}

zzfwIpv6


###################
# 🟢 WHITELISTS 🟢 #
###################
IP_WHITELIST_FULLPATH=${DOWNLOADED_LIST_DIR}autogen-whitelist.txt
buildListFromIndex \
  https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/whitelists.txt \
  "${SCRIPT_DIR}lists/whitelists.txt" "${IP_WHITELIST_FULLPATH}" all-or-nothing

fxTitle "⏬ Downloading Google IP list (complete)..."
DOWNLOADED_FILE_IPLIST_GOOGLE_ALL=${DOWNLOADED_LIST_DIR}google.txt
downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/refs/heads/main/lists/autogen/google.txt" "${DOWNLOADED_FILE_IPLIST_GOOGLE_ALL}"

## ${var,,} lowercases it: "EU", "Eu" and "eu" are the same list. Each name is a file in lists/geos/
## on GitHub, and raw.githubusercontent.com is case-sensitive: "Italy" would 404
IFS=',' read -ra GEOALLOW_WEB_COUNTRIES_ARRAY <<< "${GEOALLOW_WEB_COUNTRIES,,}"
for GEOALLOW_COUNTRY in "${GEOALLOW_WEB_COUNTRIES_ARRAY[@]}"; do

  GEOALLOW_COUNTRY=$(echo "$GEOALLOW_COUNTRY" | xargs)
  if [ -n "$GEOALLOW_COUNTRY" ]; then
    fxTitle "⏬ Downloading ${GEOALLOW_COUNTRY} IP list for geo-allow..."
    downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/${GEOALLOW_COUNTRY}.txt" "${DOWNLOADED_LIST_DIR}geoallow-${GEOALLOW_COUNTRY}.txt"
  fi
done


####################
# 🔴 BLACKLISTS 🔴 #
####################
IP_BLACKLIST_FULLPATH=${DOWNLOADED_LIST_DIR}autogen-blacklist.txt
buildListFromIndex \
  https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/blocklists.txt \
  "${SCRIPT_DIR}lists/blocklists.txt" "${IP_BLACKLIST_FULLPATH}"

DOWNLOADED_FILE_IPLIST_GOOGLE_CLOUD=${DOWNLOADED_LIST_DIR}google-cloud.txt
if [ "${ALLOW_GOOGLE_CLOUD}" != 1 ]; then

  fxTitle "⏬ Downloading Google Cloud IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/refs/heads/main/lists/autogen/google-cloud.txt" "${DOWNLOADED_FILE_IPLIST_GOOGLE_CLOUD}"
fi

## always downloaded: the zzfw_Claude ipset is used both by ALLOW_CLAUDE=1 (ACCEPT) and ALLOW_CLAUDE=0 (DROP)
fxTitle "⏬ Downloading Claude (Anthropic) IP list..."
DOWNLOADED_FILE_IPLIST_CLAUDE=${DOWNLOADED_LIST_DIR}claude.txt
downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/refs/heads/main/lists/autogen/claude.txt" "${DOWNLOADED_FILE_IPLIST_CLAUDE}"


##################
# 🔴 GEOBLOCK 🔴 #
##################
DOWNLOADED_FILE_IPLIST_GEO_ARAB=${DOWNLOADED_LIST_DIR}geos-arab.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_ARAB} != 0 ]; then

  fxTitle "⏬ Downloading 🇦🇪 Arab IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/arab.txt" "${DOWNLOADED_FILE_IPLIST_GEO_ARAB}"
fi

DOWNLOADED_FILE_IPLIST_GEO_CHINA=${DOWNLOADED_LIST_DIR}geos-china.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_CHINA} != 0 ]; then

  fxTitle "⏬ Downloading 🇨🇳 China IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/china.txt" "${DOWNLOADED_FILE_IPLIST_GEO_CHINA}"
fi

DOWNLOADED_FILE_IPLIST_GEO_INDIA=${DOWNLOADED_LIST_DIR}geos-india.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_INDIA} != 0 ]; then

  fxTitle "⏬ Downloading 🇮🇳 India IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/india.txt" "${DOWNLOADED_FILE_IPLIST_GEO_INDIA}"
fi

DOWNLOADED_FILE_IPLIST_GEO_KOREA=${DOWNLOADED_LIST_DIR}geos-korea.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_KOREA} != 0 ]; then

  fxTitle "⏬ Downloading 🇰🇷 Korea IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/korea.txt" "${DOWNLOADED_FILE_IPLIST_GEO_KOREA}"
fi

DOWNLOADED_FILE_IPLIST_GEO_RUSSIA=${DOWNLOADED_LIST_DIR}geos-russia.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_RUSSIA} != 0 ]; then

  fxTitle "⏬ Downloading 🇷🇺 Russia IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/russia.txt" "${DOWNLOADED_FILE_IPLIST_GEO_RUSSIA}"
fi

DOWNLOADED_FILE_IPLIST_GEO_SOUTH_AMERICA=${DOWNLOADED_LIST_DIR}geos-south-america.txt
if [ "${GEOBLOCK}" != 0 ] && [ ${GEOBLOCK_SOUTH_AMERICA} != 0 ]; then

  fxTitle "⏬ Downloading 🇧🇷 South America IP list..."
  downloadList "https://raw.githubusercontent.com/TurboLabIt/zzfirewall/main/lists/geos/south-america.txt" "${DOWNLOADED_FILE_IPLIST_GEO_SOUTH_AMERICA}"
fi


function zzfwReset()
{
  fxTitle "❤️‍🩹 Reset the ${ZZFW_CHAIN} chain..."

  fxIptablesCreateChainIfNotExists "$ZZFW_CHAIN" silent

  iptables -C INPUT -j "$ZZFW_CHAIN" -m comment --comment "(zzfw)" >/dev/null 2>&1
  INPUT_CHAIN_CONTAINS=$?

  if [ "$INPUT_CHAIN_CONTAINS" != 0 ]; then

    fxInfo "🔗 Hooking ${ZZFW_CHAIN} to INPUT"
    iptables -A INPUT -j "$ZZFW_CHAIN" -m comment --comment "(zzfw)"
  fi

  iptables -P INPUT ACCEPT
  iptables -F "$ZZFW_CHAIN"
}


## 🧹 zzfwFlushIpsets() used to empty every zzfw_* set before refilling it. It's gone on purpose:
## emptying the live sets is exactly what createIpSet now avoids, by swapping in the new content.
## zzfirewall-reset.sh is the place for a real flush


## 👉 the chain is NOT torn down here: the ipsets below are swapped in atomically, so the
## previous rules keep protecting the box, with the previous lists, for the whole build.
## zzfwReset runs further down, right before the chain is rebuilt


function createIpSet()
{
  local SET_NAME="$1"
  local SOURCE_FILE="$2"

  if [ ! -f "${SOURCE_FILE}" ]; then

    ## a failed download must not wipe the list which is protecting the box right now
    fxWarning "🧱 ${SET_NAME}: ##${SOURCE_FILE}## not found, keeping the current content"
    return 0
  fi

  fxTitle "🧱 Building ipset ${SET_NAME} from file..."

  ## maxelem is a ceiling, not a preallocation: an empty set measures the very same 1968 bytes at
  ## 200k, 500k or 2M, while a full one costs ~31 bytes/entry. Headroom is therefore free, and we
  ## want it: the blacklist is at ~107k and AbuseIPDB is pulled with limit=500000, uncapped.
  ## Going over the ceiling is not a failed update, it's a silent one: ipset restore aborts at the
  ## first refused entry and the half-filled set gets swapped in anyway
  local SET_PARAMS="nethash -exist hashsize 65536 maxelem 500000"
  local NEW_SET_NAME=${SET_NAME}_new
  local RESTORE_FILE=${DOWNLOADED_LIST_DIR}${SET_NAME}.restore

  ## the live set is never emptied: it keeps protecting the box, with its previous content,
  ## until the new one is complete and swapped in
  ipset create ${SET_NAME} ${SET_PARAMS}
  ipset destroy ${NEW_SET_NAME} 2>/dev/null
  ipset create ${NEW_SET_NAME} ${SET_PARAMS}

  ## one single ipset process for the whole list, instead of one per line: ~100x faster (#9).
  ## tr: CRLF lines would abort the whole restore, while a per-line add just skipped them
  ## $1: an entry can be followed by an inline comment
  tr -d '\r' < "${SOURCE_FILE}" | \
    awk -v s="${NEW_SET_NAME}" '$1 !~ /^#/ && NF > 0 {print "add " s " " $1 " -exist"}' > "${RESTORE_FILE}"

  if [ ! -s "${RESTORE_FILE}" ]; then

    ## same as above: an empty or garbled download must not disable a blocklist
    fxWarning "🧱 ${SET_NAME}: no usable entry in ##${SOURCE_FILE}##, keeping the current content"
    ipset destroy ${NEW_SET_NAME}
    return 0
  fi

  ipset restore < "${RESTORE_FILE}"

  ## the log is written once, instead of one append per entry
  cat "${RESTORE_FILE}" >> "${IP_LOG_FILE}"

  ## atomic: every rule matching ${SET_NAME} switches to the new content on this very line
  ipset swap ${NEW_SET_NAME} ${SET_NAME}
  ipset destroy ${NEW_SET_NAME}

  fxOK "${SET_NAME}: $(ipset list ${SET_NAME} | awk '/Number of entries/{print $4}') entries"
}


function insertBeforeIpsetRules()
{
  fxTitle "🚪Insert pre-ipset rules"

  MSG="🏡 Allow from loopback"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -i lo -j ACCEPT -m comment --comment "$MSG (zzfw)"

  MSG="🎅 Drop XMAS packets"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -p tcp --tcp-flags ALL ALL -j DROP -m comment --comment "$MSG (zzfw)"

  MSG="💩 Drop null packets"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -p tcp --tcp-flags ALL NONE -j DROP -m comment --comment "$MSG (zzfw)"

  if [ "${ALLOW_FROM_LAN}" = 1 ]; then

    MSG="🏡 Allow connections from LAN"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -s 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16 -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi

  ## https://serverfault.com/q/1128226/188704
  # Keep this before the blocklists, otherwise the system can't connect out to blocked addresses (e.g.: Google Cloud)
  #
  ## --ctdir REPLY is what limits this accept to the case described above, and it's the whole
  ## point of it: only the traffic coming back from a connection *we* opened is accepted here.
  ## An INBOUND connection (they opened it -> the packets we receive are ORIGINAL) is left to
  ## walk the rest of the chain instead: if its source is meanwhile in one of the blocklists, it
  ## now hits that DROP rule and dies, instead of living forever thanks to this accept. See #6
  MSG="📤 Allow EST,REL (reply direction: our own outbound connections)"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -m conntrack --ctstate ESTABLISHED,RELATED --ctdir REPLY -j ACCEPT -m comment --comment "$MSG (zzfw)"

  if [ "${ALLOW_WEBSERVER_FROM_WHITELIST}" != 0 ]; then

    MSG="👐 HTTP(s) whitelist ipset"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -m set --match-set zzfw_Whitelist src -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi
}


function insertAfterIpsetRules()
{
  fxTitle "🚪Insert post-ipset rules"
  
  ## keep this as high as possible, so that we traverse less rules on access
  if [ "${ALLOW_WEBSERVER}" != 0 ]; then

    MSG="🌎 Allow HTTP/HTTPS"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -j ACCEPT -m comment --comment "$MSG (zzfw)"

  else

    ## allow access from specific countries even when ALLOW_WEBSERVER=0
    for GEOALLOW_COUNTRY in "${GEOALLOW_WEB_COUNTRIES_ARRAY[@]}"; do
      GEOALLOW_COUNTRY=$(echo "$GEOALLOW_COUNTRY" | xargs)
      if [ -n "$GEOALLOW_COUNTRY" ]; then
        MSG="🌍 Allow HTTP/HTTPS from ${GEOALLOW_COUNTRY}"
        echo "$MSG"
        iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -m set --match-set "zzfw_GeoAllow_${GEOALLOW_COUNTRY}" src -j ACCEPT -m comment --comment "$MSG (zzfw)"
      fi
    done
  fi

  if [ "${ALLOW_SECURE_IMAP}" != 0 ]; then

    MSG="📧 Allow secure IMAP over TLS/SSL"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 993 -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi

  if [ "${ALLOW_SECURE_POP3}" != 0 ]; then

    MSG="📧 Allow secure POP3 over TLS/SSL"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 995 -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi

  MSG="🐧 Allow SSH"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -p tcp --dport 22 -j ACCEPT -m comment --comment "$MSG (zzfw)"

  if [ "${ALLOW_FTP}" != 0 ]; then

    MSG="📁 Allow FTP"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 20,21,990,2121:2221 -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi

  if [ "${ALLOW_SMTP}" != 0 ]; then
  
    MSG="💌 Allow SMTP"
    echo "$MSG"
    iptables -A "$ZZFW_CHAIN" -p tcp --dport 25 -j ACCEPT -m comment --comment "$MSG (zzfw)"
  fi
  
  if [ ! -z "${PRE_DROP_SCRIPT}" ]; then
  
    fxTitle "💨 Running ${PRE_DROP_SCRIPT}..."
    ## custom rules must target the exported $ZZFW_CHAIN: rules appended to INPUT would sit below the jump, never reached
    bash "$PRE_DROP_SCRIPT"
  fi
  
  MSG="🏓 Allow ICMP (ping)"
  echo "$MSG"
  iptables -A "$ZZFW_CHAIN" -p icmp -j ACCEPT -m comment --comment "$MSG (zzfw)"

  MSG="🛑 Drop everything else"
  fxTitle "$MSG"
  iptables -A "$ZZFW_CHAIN" -j DROP -m comment --comment "$MSG (zzfw)"
}


createIpSet zzfw_Whitelist "$IP_WHITELIST_FULLPATH"
for GEOALLOW_COUNTRY in "${GEOALLOW_WEB_COUNTRIES_ARRAY[@]}"; do
  GEOALLOW_COUNTRY=$(echo "$GEOALLOW_COUNTRY" | xargs)
  if [ -n "$GEOALLOW_COUNTRY" ]; then
    createIpSet "zzfw_GeoAllow_${GEOALLOW_COUNTRY}" "${DOWNLOADED_LIST_DIR}geoallow-${GEOALLOW_COUNTRY}.txt"
  fi
done

createIpSet zzfw_Blacklist "$IP_BLACKLIST_FULLPATH"
createIpSet zzfw_GoogleCloud "$DOWNLOADED_FILE_IPLIST_GOOGLE_CLOUD"
createIpSet zzfw_GoogleAll "$DOWNLOADED_FILE_IPLIST_GOOGLE_ALL"
createIpSet zzfw_Claude "$DOWNLOADED_FILE_IPLIST_CLAUDE"

createIpSet zzfw_GeoArab "$DOWNLOADED_FILE_IPLIST_GEO_ARAB"
createIpSet zzfw_GeoChina "$DOWNLOADED_FILE_IPLIST_GEO_CHINA"
createIpSet zzfw_GeoIndia "$DOWNLOADED_FILE_IPLIST_GEO_INDIA"
createIpSet zzfw_GeoKorea "$DOWNLOADED_FILE_IPLIST_GEO_KOREA"
createIpSet zzfw_GeoRussia "$DOWNLOADED_FILE_IPLIST_GEO_RUSSIA"
createIpSet zzfw_GeoSouthAmerica "$DOWNLOADED_FILE_IPLIST_GEO_SOUTH_AMERICA"


fxTitle "🧹 Delete the temp folder..."
rm -rf $DOWNLOADED_LIST_DIR


## every ipset is ready: only now the chain is torn down and rebuilt, so it's unprotected
## for the few milliseconds this takes, instead of for the whole download+build
zzfwReset
insertBeforeIpsetRules


## keep zzfw_Claude before zzfw_Blacklist (ALLOW_CLAUDE=1 must win even if a Claude IP gets blacklisted)
## and before the Google rules (most Claude IPs fall inside Google Cloud ranges, so a later rule
## would be shadowed by zzfw_GoogleCloud (DROP) / zzfw_GoogleAll (ACCEPT))
if [ "${ALLOW_CLAUDE}" = 1 ]; then

  ## bash arithmetic truncates, so odd values round down
  CLAUDE_CONN_PER_SEC=$(( CLAUDE_MAX_CONNECTIONS / 2 ))

  fxTitle "🟢 Enable ipset zzfw_Claude (HTTP/HTTPS only, ${CLAUDE_CONN_PER_SEC} new conn/s, ${CLAUDE_MAX_CONNECTIONS} concurrent)..."

  ## both limits are aggregate: they apply to all the Claude IPs combined, not to each IP
  iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -m set --match-set zzfw_Claude src \
    -m conntrack --ctstate NEW -m connlimit --connlimit-above ${CLAUDE_MAX_CONNECTIONS} --connlimit-mask 0 \
    -j DROP -m comment --comment "🛑 Claude, ${CLAUDE_MAX_CONNECTIONS}+ concurrent conn (zzfw)"

  ## --ctstate NEW: only new connections count against the limit (established traffic is accepted right below)
  iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -m set --match-set zzfw_Claude src \
    -m conntrack --ctstate NEW -m limit --limit ${CLAUDE_CONN_PER_SEC}/second --limit-burst ${CLAUDE_MAX_CONNECTIONS} \
    -j ACCEPT -m comment --comment "🟢 Claude, max ${CLAUDE_CONN_PER_SEC} conn/s (zzfw)"

  ## a connection accepted by the limiter above must be able to carry on: the EST,REL accept at the
  ## top of the chain no longer covers it, being limited to the reply direction. Without this, every
  ## Claude request would be dropped right after its very first packet by the over-limit rule below
  iptables -A "$ZZFW_CHAIN" -m set --match-set zzfw_Claude src \
    -m conntrack --ctstate ESTABLISHED,RELATED \
    -j ACCEPT -m comment --comment "🟢 Claude, established (zzfw)"

  ## over-limit traffic must be dropped here: if it fell through, 216.73.216.0/22 (not a Google Cloud IP)
  ## would reach the ALLOW_WEBSERVER ACCEPT, defeating the limits
  iptables -A "$ZZFW_CHAIN" -m set --match-set zzfw_Claude src -j DROP -m comment --comment "🛑 Claude, over-limit (zzfw)"

else

  fxTitle "🛑 Enable ipset zzfw_Claude..."
  iptables -A "$ZZFW_CHAIN" -m set --match-set zzfw_Claude src -j DROP -m comment --comment "🛑 Claude (zzfw)"
fi

fxTitle "🛑 Enable ipset zzfw_Blacklist..."
iptables -A "$ZZFW_CHAIN" -m set --match-set zzfw_Blacklist src -j DROP -m comment --comment "🛑 Blacklist (zzfw)"

if [ "${ALLOW_GOOGLE_CLOUD}" != 1 ]; then

  fxTitle "🛑 Enable ipset zzfw_GoogleCloud..."
  iptables -A "$ZZFW_CHAIN" -m set --match-set zzfw_GoogleCloud src -j DROP -m comment --comment "🛑 Google Cloud (zzfw)"
fi

fxTitle "🟢 Enable ipset zzfw_Google..."
iptables -A "$ZZFW_CHAIN" -p tcp -m multiport --dport 80,443 -m set --match-set zzfw_GoogleAll src -j ACCEPT -m comment --comment "🟢 Google (zzfw)"


function addDropRule()
{
  if [ "${GEOBLOCK}" = 0 ] || [ "${2}" = 0 ]; then
    return 0
  fi

  echo "🛑 Enable ipset ${1}..."
  iptables -A "$ZZFW_CHAIN" -m set --match-set ${1} src -j DROP -m comment --comment "🛑 ${1} (zzfw)"
}

addDropRule zzfw_GeoArab "${GEOBLOCK_ARAB}"
addDropRule zzfw_GeoChina "${GEOBLOCK_CHINA}"
addDropRule zzfw_GeoIndia "${GEOBLOCK_INDIA}"
addDropRule zzfw_GeoKorea "${GEOBLOCK_KOREA}"
addDropRule zzfw_GeoRussia "${GEOBLOCK_RUSSIA}"
addDropRule zzfw_GeoSouthAmerica "${GEOBLOCK_SOUTH_AMERICA}"

insertAfterIpsetRules


## Pure-FTPd marks its own packets with IP TOS 0x10 (control) / 0x08 (data). Along some paths
## (seen on OVH) the marked replies get dropped on and off, while unmarked traffic from the same
## box flows fine: the client logs in, then stalls on the listing. Clearing the mark fixes it.
## Own chain in mangle/OUTPUT: flushed and rebuilt on every run, just like $ZZFW_CHAIN
function zzfwFtpClearTos()
{
  local MANGLE_CHAIN=${ZZFW_CHAIN}_MANGLE

  fxTitle "📁 Clear the TOS mark from outgoing FTP packets..."

  iptables -t mangle -N "$MANGLE_CHAIN" >/dev/null 2>&1

  iptables -t mangle -C OUTPUT -j "$MANGLE_CHAIN" -m comment --comment "(zzfw)" >/dev/null 2>&1
  if [ $? != 0 ]; then

    fxInfo "🔗 Hooking ${MANGLE_CHAIN} to mangle/OUTPUT"
    iptables -t mangle -A OUTPUT -j "$MANGLE_CHAIN" -m comment --comment "(zzfw)"
  fi

  iptables -t mangle -F "$MANGLE_CHAIN"

  if [ "${ALLOW_FTP}" = 0 ]; then

    fxInfo "ALLOW_FTP=0, skipping"
    return 0
  fi

  MSG="📁 FTP: clear TOS/DSCP"
  echo "$MSG"
  iptables -t mangle -A "$MANGLE_CHAIN" -p tcp -m multiport --sport 20,21,990,2121:2221 -j DSCP --set-dscp 0 -m comment --comment "$MSG (zzfw)"
}

zzfwFtpClearTos

bash "${SCRIPT_DIR}whitelister/whitelister.sh"


fxTitle "🍃 Looking for pure-ftpd..."
if [ -d /etc/pure-ftpd/conf/ ]; then
  
  fxOK "pure-ftpd found! Updating PassivePortRange..."
  rm -f /etc/pure-ftpd/conf/PassivePortRange
  
  if [ -f "/usr/local/turbolab.it/webstackup/config/pure-ftpd/PassivePortRange" ]; then
  
    ln -s "/usr/local/turbolab.it/webstackup/config/pure-ftpd/PassivePortRange" "/etc/pure-ftpd/conf/PassivePortRange"

  else
  
    curl -fo "/etc/pure-ftpd/conf/PassivePortRange" https://raw.githubusercontent.com/TurboLabIt/webstackup/master/config/pure-ftpd/PassivePortRange
  fi
  
  ls -la /etc/pure-ftpd/conf/
  cat /etc/pure-ftpd/conf/PassivePortRange
  service pure-ftpd restart
  
else

  fxInfo "pure-ftpd not found. No PassivePortRange update"
fi


fxTitle "🧱🧱🧱 FINAL FIREWALL STATUS 🧱🧱🧱"
iptables -nL
iptables -t mangle -nL "${ZZFW_CHAIN}_MANGLE"

if [ -f /proc/net/if_inet6 ]; then
  ip6tables -nL "$ZZFW_CHAIN"
fi

fxTitle "Need the log?"
fxMessage "nano ${IP_LOG_FILE}"

fxEndFooter
