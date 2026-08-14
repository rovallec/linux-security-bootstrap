#!/usr/bin/env bash
set -Eeuo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SENTINEL_PACKAGE="$SCRIPT_DIR/SentinelAgent_linux_x86_64_v26_1_3_2.deb"
readonly UEMS_PACKAGE="$SCRIPT_DIR/GlobalInfrastructure_UEMSLinuxAgent_X64_public.zip"
readonly AZURE_CONFIG="/etc/server-bootstrap/azure.json"
readonly SENTINEL_SHA256="29b41747459c23d9e1baf5dcee8fde5fbe26a26d2ce23c00c1c5bd30ce62e7e9"
readonly UEMS_SHA256="d3ed3a65fc6c67ac995914650ea5288d99aa3700ec32912c264a5bc1a0484f97"

log() { printf '[bootstrap] %s\n' "$*"; }
die() { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run this installer as root."
[[ "$(uname -m)" == "x86_64" ]] || die "Only x86_64 is supported by the bundled agents."
[[ -r /etc/os-release ]] || die "Cannot identify the operating system."
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "This installer supports Ubuntu only."
[[ -f "$SENTINEL_PACKAGE" && -f "$UEMS_PACKAGE" ]] || die "Bundled agent packages are missing. Clone the complete repository."
echo "$SENTINEL_SHA256  $SENTINEL_PACKAGE" | sha256sum --check --status || die "SentinelOne package checksum failed."
echo "$UEMS_SHA256  $UEMS_PACKAGE" | sha256sum --check --status || die "ManageEngine package checksum failed."

export DEBIAN_FRONTEND=noninteractive
log "Installing prerequisites"
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg jq pamtester unzip

[[ -r "$AZURE_CONFIG" ]] || die "$AZURE_CONFIG is missing. This server must be provisioned once with its Azure Key Vault identity."
AZURE_TENANT_ID="$(jq -er '.tenantId' "$AZURE_CONFIG")"
AZURE_CLIENT_ID="$(jq -er '.clientId' "$AZURE_CONFIG")"
AZURE_CLIENT_SECRET="$(jq -er '.clientSecret' "$AZURE_CONFIG")"
AZURE_KEY_VAULT="$(jq -er '.keyVault // "AzureDefaultTokensRepo"' "$AZURE_CONFIG")"

log "Reading deployment secrets from Azure Key Vault"
access_token="$(curl --fail --silent --show-error --request POST \
  --data-urlencode "client_id=$AZURE_CLIENT_ID" \
  --data-urlencode "client_secret=$AZURE_CLIENT_SECRET" \
  --data-urlencode 'scope=https://vault.azure.net/.default' \
  --data-urlencode 'grant_type=client_credentials' \
  "https://login.microsoftonline.com/$AZURE_TENANT_ID/oauth2/v2.0/token" | jq -er '.access_token')"

get_secret() {
  curl --fail --silent --show-error \
    -H "Authorization: Bearer $access_token" \
    "https://${AZURE_KEY_VAULT}.vault.azure.net/secrets/$1?api-version=7.4" | jq -er '.value'
}

sentinel_token="$(get_secret SentinelOneToken)"
duo_host="$(get_secret DuoAPIHostname)"
duo_skey="$(get_secret DuoSecretKey)"
duo_ikey="$(get_secret DuoIntegrationKey)"
uems_serverinfo="$(get_secret ManageEngineServerInfo)"
unset access_token AZURE_CLIENT_SECRET

log "Installing SentinelOne"
if ! dpkg-query -W -f='${Status}' sentinelagent 2>/dev/null | grep -q 'install ok installed'; then
  dpkg -i "$SENTINEL_PACKAGE" || apt-get install -f -y
fi
sentinelctl="/opt/sentinelone/bin/sentinelctl"
[[ -x "$sentinelctl" ]] || die "SentinelOne installed but sentinelctl was not found."
sentinel_management_status="$("$sentinelctl" management status 2>/dev/null || true)"
if grep -Eq '^Site-Key[[:space:]]+[^[:space:]]+' <<<"$sentinel_management_status" \
  && ! grep -Eq '^Site-Key[[:space:]]+undefined[[:space:]]*$' <<<"$sentinel_management_status"; then
  log "SentinelOne is already registered; preserving its management configuration"
else
  "$sentinelctl" management token set "$sentinel_token"
fi
unset sentinel_token
"$sentinelctl" control start || systemctl restart sentinelone 2>/dev/null || true

log "Installing ManageEngine UEMS Linux Agent"
if [[ ! -d /usr/local/manageengine/uems_agent ]]; then
  uems_tmp="$(mktemp -d)"
  trap 'rm -rf -- "${uems_tmp:-}"' EXIT
  unzip -q "$UEMS_PACKAGE" -d "$uems_tmp"
  printf '%s' "$uems_serverinfo" > "$uems_tmp/serverinfo.json"
  chmod 0600 "$uems_tmp/serverinfo.json"
  chmod 0700 "$uems_tmp/UEMS_LinuxAgent_x64.bin"
  (cd "$uems_tmp" && ./UEMS_LinuxAgent_x64.bin)
  rm -rf -- "$uems_tmp"
  unset uems_tmp
  trap - EXIT
fi
unset uems_serverinfo

log "Installing Duo Unix"
curl --fail --silent --show-error https://duo.com/DUO-GPG-PUBLIC-KEY.asc \
  | gpg --dearmor --yes -o /etc/apt/trusted.gpg.d/duo.gpg
printf '%s\n' 'deb [arch=amd64] https://pkg.duosecurity.com/Ubuntu noble main' \
  > /etc/apt/sources.list.d/duosecurity.list
apt-get update
apt-get install -y duo-unix
PAM_DUO_MODULE="$(dpkg -L duo-unix | awk '/\/pam_duo[.]so$/ { print; exit }')"
[[ -f "$PAM_DUO_MODULE" ]] || die "duo-unix installed but pam_duo.so was not found. SSH was not changed."

install -d -m 0700 /etc/duo
write_duo_config() {
  local failmode="$1"
  install -m 0600 /dev/null /etc/duo/pam_duo.conf
  cat > /etc/duo/pam_duo.conf <<EOF
[duo]
ikey = $duo_ikey
skey = $duo_skey
host = $duo_host
failmode = $failmode
pushinfo = yes
autopush = yes
prompts = 1
EOF
}

# Validate the exact Duo identity before changing PAM or sshd. The UNIX
# application must contain an enrolled user matching the Linux login name.
readonly DUO_SSH_USER="${DUO_SSH_USER:-root}"
write_duo_config secure
cat > /etc/pam.d/server-bootstrap-duo-test <<EOF
auth required $PAM_DUO_MODULE
account required pam_permit.so
EOF
log "Duo preflight for '$DUO_SSH_USER': approve the Push notification to continue"
if ! pamtester server-bootstrap-duo-test "$DUO_SSH_USER" authenticate; then
  rm -f /etc/pam.d/server-bootstrap-duo-test
  die "Duo preflight failed. SSH was not changed. Confirm that '$DUO_SSH_USER' exists in Duo and has an active Push device."
fi
rm -f /etc/pam.d/server-bootstrap-duo-test
write_duo_config safe
unset duo_ikey duo_skey duo_host

backup_dir="/var/backups/server-bootstrap/$(date -u +%Y%m%dT%H%M%SZ)"
install -d -m 0700 "$backup_dir"
cp -a /etc/pam.d/sshd "$backup_dir/pam-sshd"
cp -a /etc/ssh/sshd_config "$backup_dir/sshd_config"
[[ ! -d /etc/ssh/sshd_config.d ]] || cp -a /etc/ssh/sshd_config.d "$backup_dir/sshd_config.d"

if ! grep -q 'server-bootstrap Duo' /etc/pam.d/sshd; then
  sed -i "/^[[:space:]]*@include[[:space:]]\\+common-auth[[:space:]]*$/a\\# server-bootstrap Duo: password succeeds first, then Duo Push\\nauth required $PAM_DUO_MODULE" /etc/pam.d/sshd
fi

install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-duo.conf <<'EOF'
UsePAM yes
KbdInteractiveAuthentication yes
UseDNS no
PasswordAuthentication no
AuthenticationMethods keyboard-interactive:pam
PermitRootLogin yes
EOF

install -d -m 0755 /run/sshd
sshd_effective="$(sshd -T 2>/dev/null)" || sshd_effective=""
if [[ -z "$sshd_effective" ]] \
  || ! grep -qx 'usepam yes' <<<"$sshd_effective" \
  || ! grep -qx 'kbdinteractiveauthentication yes' <<<"$sshd_effective" \
  || ! grep -qx 'passwordauthentication no' <<<"$sshd_effective" \
  || ! grep -qx 'authenticationmethods keyboard-interactive:pam' <<<"$sshd_effective"; then
  cp -a "$backup_dir/pam-sshd" /etc/pam.d/sshd
  cp -a "$backup_dir/sshd_config" /etc/ssh/sshd_config
  rm -f /etc/ssh/sshd_config.d/00-duo.conf
  die "Effective sshd validation failed; SSH/PAM changes were rolled back."
fi
systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service

log "Installation complete: SentinelOne, ManageEngine UEMS, and Duo for SSH are configured."
log "SSH/PAM backup: $backup_dir"
