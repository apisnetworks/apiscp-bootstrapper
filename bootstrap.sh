#!/bin/bash
# shellcheck disable=2031,2030
set -euo pipefail
IFS=$'\n\t'

YUM_BIN=/usr/bin/dnf
APNSCP_REPO="${APNSCP_REPO:-https://gitlab.com/apisnetworks/apnscp.git}"
LICENSE_URL="https://bootstrap.apnscp.com/"
APNSCP_HOME=/usr/local/apnscp
LICENSE_KEY="${APNSCP_HOME}/config/license.pem"
LICENSE_CA="${APNSCP_HOME}/resources/apnscp.ca"
# Assigns a hostname beneath panel.dev to a trial license when system_hostname
# is "auto" or empty, see request_hostname
DNS_URL="${DNS_URL:-https://license.apiscp.com/dns}"
DNS_CA="${DNS_CA:-$LICENSE_CA}"
LOG_PATH="${LOG_PATH:-/root/apnscp-bootstrapper.log}"
# Feeling feisty and want to use screen or nohup
WRAPPER=${WRAPPER:-""}
RELEASE="${RELEASE:-""}"
APNSCP_VARS_FILE="${APNSCP_HOME}/resources/playbooks/apnscp-vars.yml"
ANSIBLE_BIN=${ANSIBLE_BIN:-ansible-playbook}
#PYTHON_VERSION="python2.7"
#STRATEGY_PLUGIN_DIR="/usr/lib/${PYTHON_VERSION}/site-packages/ansible_mitogen/plugins/strategy"
BOOTSTRAP_STUB="/root/resume_apnscp_setup.sh"
BOOTSTRAP_COMMAND="cd "${APNSCP_HOME}/resources/playbooks" && env ANSIBLE_LOG_PATH=${LOG_PATH} BOOTSTRAP_SH=${BOOTSTRAP_STUB} $WRAPPER $ANSIBLE_BIN -l localhost -c local bootstrap.yml"
KEY_UA="apnscp bootstrapper"
EXTRA_VARS=()
BOLD="\e[1m"
EMODE="\e[0m"
RED="\e[31m"
GREEN="\e[32m"

fatal() {
	echo -e "${RED}${BOLD}ERR:${EMODE} $1"
	echo -e "${RED}Installation failed${EMODE}"
	popd > /dev/null 2>&1
	exit 1
}

is_os() {
	case ${1,,} in
		"redhat") [[ -f /etc/redhat-release ]] && grep -q "Red Hat" /etc/redhat-release
			return $?;;
		"centos") [[ -f /etc/centos-release ]] && grep -q "CentOS" /etc/centos-release
			return $?;;
		"alma") [[ -f /etc/redhat-release ]] && grep -q "AlmaLinux" /etc/redhat-release
			return $?;;
		"rocky") [[ -f /etc/redhat-release ]] && grep -q "Rocky Linux" /etc/redhat-release
			return $?;;
		*) fatal "Unknown OS $1"
	esac
}

is_10() {
	local FILE=/etc/redhat-release
	grep -qE '\s10(\.|$)' $FILE
	return $?
}

is_9() {
	local FILE=/etc/redhat-release
	grep -qE '\s9(\.|$)' $FILE
	return $?
}

is_8() {
	local FILE=/etc/centos-release
	[[ -f /etc/redhat-release ]] && FILE=/etc/redhat-release
	grep -qE '\s8(\.|$)' $FILE
	return $?
}

is_7() {
	local FILE=/etc/centos-release
	[[ -f /etc/redhat-release ]] && FILE=/etc/redhat-release
	grep -qE '\s7(\.|$)' $FILE
	return $?
}

is_stream() {
	local FILE=/etc/centos-release
	[[ -f $FILE ]] && grep -qE " [[:digit:]]{1,}$" $FILE
	return $?
}

as_major() {
	if is_10; then
		echo "10"
	elif is_9; then
		echo "9"
	elif is_8; then
		echo "8"
	else
		echo "7"
	fi
}

# Further adjustments unnecessary
APNSCP_YUM="http://yum.apnscp.com/apnscp-release-latest-$(as_major).noarch.rpm"
RHEL_EPEL_URL="https://dl.fedoraproject.org/pub/epel/epel-release-latest-$(as_major).noarch.rpm"

[[ -z "$(as_major)" ]] && fatal "Unsupported OS release"
test -z "${DEBUG+x}" && test -f "$(dirname "$LICENSE_KEY")/config.ini" && fatal "ApisCP already installed"
test -n "${DEBUG+x}" && EXTRA_VARS+=("apnscp_update_policy='edge'") && RELEASE=${RELEASE:-master}
if is_7; then
	fatal "CentOS 7 went EOL June 30, 2024. It is no longer supported for new installs."
fi

if test $EUID -ne 0; then
	fatal "This script must be run as root"
fi

umask 0022

set_selinux_context_types() {
	[[ -f /usr/sbin/selinuxenabled ]] || return
	test ! selinuxenabled && return
	# Rocky creates .lock files as etc_t. shadow_t needed
	LOCKS="shadow gshadow .pwd group passwd"
	for LOCK in $LOCKS; do
		[[ -f "/etc/${LOCK}.lock" ]] || continue
		chcon -t shadow_t "/etc/${LOCK}.lock"
	done
}

force_upgrade() {
	local FILE=/etc/centos-release
	[[ -f /etc/redhat-release ]] && FILE=/etc/redhat-release

	if ! grep -qE '\b(8\.[1-9]|9\.1)' "$FILE"; then
		echo -e "${BOLD}Updating OS. Old version detected!${EMODE}"
		$YUM_BIN upgrade -y --disablerepo="apnscp*" --nobest
		return $?
	fi

	REPO=centos-repos
	if is_os centos; then
		if grep -qE '\b8\.([3-9]|1[0-9])' "$FILE"; then
			REPO="centos-linux-repos"
		fi
	elif is_os alma; then
		REPO="almalinux-release"
	elif is_os rocky; then
		REPO="rocky-release"
	else
		return 0
	fi

	# Force repo update as necessary
	$YUM_BIN update --disablerepo="apnscp*" --nobest -y "$REPO"
	$YUM_BIN update --disablerepo="apnscp*" --nobest -y
	return 0
}

install_yum_pkg() {
	# bash 3.x requires assignment for [@] dereferencing
	declare -a ARGS

	[[ -f /etc/yum.repos.d/epel-testing.repo ]] && ARGS+=("--enablerepo=epel-testing")
	{ [[ ! -f "$LICENSE_KEY" ]] || [[ ! -f "$LICENSE_CA" ]]; } && ARGS+=(--disablerepo='apnscp*')
	ARGS+=("--")
	$YUM_BIN -y "${ARGS[@]}" install "$@"
	STATUS=$?
	if [[ $STATUS -ne 0 ]] ; then
		fatal "failed to install RPM $*"
	fi
}

install_mitogen() {
	local SPEC="mitogen"
	is_8 && SPEC="mitogen<0.3"
	python3 -m pip install "$SPEC"
}

# Resolve mitogen_linear strategy path
mitogen_path() {
	local MITOGENPATH
	MITOGENPATH="$(/usr/bin/python3 -c 'import mitogen; import os; print(os.path.dirname(mitogen.__path__[0]));' 2> /dev/null || true)"
	if [[ -n "$MITOGENPATH" ]]; then
		echo "${MITOGENPATH}/ansible_mitogen/plugins/strategy"
		return 0
	fi
	echo "$MITOGENPATH"
	return 1
}

provisional_copy_config() {
	([[ ! -f /root/"$(basename "${APNSCP_VARS_FILE}")" ]] && cp "${APNSCP_VARS_FILE}" /root) || true
}

set_vars() {
	test "${#EXTRA_VARS[@]}" -eq 0 && return
	provisional_copy_config
	VARS_FILE="/root/$(basename "${APNSCP_VARS_FILE}")"
	for VAR in "${EXTRA_VARS[@]}"; do
		( gawk '
		{
			idx = index($0,"=")
			if (idx == 0) {
				# Garbage input
				exit
			}
			VAR[1] = substr($0, 0, idx-1);
			VAR[2] = substr($0, idx+1);
			regex = "^"VAR[1]":"
			found = 0
			if (VAR[2] ~ /^\[/) {
				VAR[2] = "\042"VAR[2]"\042"
			}
			while (( getline line < "'"$VARS_FILE"'") > 0 ) {
				where = match(line, regex)
				if (where != 0) {
					print VAR[1]": "VAR[2]
					found=1
				} else {
					print line;
				}
			}
			if (!found) {
				print VAR[1]": "VAR[2]
			}
		}' <<< "$VAR") > "${VARS_FILE}.$$" && mv "${VARS_FILE}.$$" "$VARS_FILE"
	done
}

prompt_edit() {
	test -t 1 || return 1
	while true; do
		read -r -t 30 -p "Do you wish to edit initial configuration? Installation resumes in 30 seconds automatically. [y/n] " yn < /dev/tty
		STATUS=$?
		test $STATUS -ne 0 && return 1
		case $yn in
				[Yy]* ) return 0;;
				[Nn]* ) return 1;;
				* ) echo "Please answer yes or no.";;
		esac
	done
}

save_exit() {
	echo -e "#!/bin/sh\n${BOOTSTRAP_COMMAND}" > "${BOOTSTRAP_STUB}"
	chmod 755 "${BOOTSTRAP_STUB}"
	provisional_copy_config
	echo -e "${GREEN}SUCCESS! apnscp-vars.yml has been copied to /root${EMODE}"
	echo ""
	echo "Edit apnscp-vars.yml with nano or vi:"
	echo -e "${BOLD}nano /root/apnscp-vars.yml${EMODE}"
	echo ""
	echo "Make changes then rerun the bootstrapper as:"
	echo -e "${BOLD}sh ${BOOTSTRAP_STUB}${EMODE}"
	exit 0
}

activate_key() {
	KEY=$1
	CN=${2:+/$2}
	[[ ${#KEY} -ge 10 ]] || fatal "Invalid activation key. Visit https://my.apiscp.com to purchase a key"
	fetch_license /activate/"$KEY""$CN"
	return 0
}

fetch_license() {
	URL=${1:-""}
	TMPKEY=$(mktemp license.XXXXXX)
	CODE=""
	ERROR=""
	$YUM_BIN clean all
	install_yum_pkg curl

	ERRFILE=$(mktemp)
	STATUS=0
	CODE=$(curl -sS -w '%{http_code}' -A "$KEY_UA" -o "$TMPKEY" "${LICENSE_URL}${URL}" 2> "$ERRFILE")
	STATUS=$?
	ERROR=$(<"$ERRFILE")
	rm -f "$ERRFILE"

	if [[ $CODE -ge 300 || $CODE -lt 200 ]]; then
		ERROR="$(cat "$TMPKEY")"
		rm -f "$TMPKEY"
	fi
	[[ $STATUS -ne 0 || $CODE -ge 300 || $CODE -lt 200 ]] && fatal "Failed to fetch activation key: ($CODE) ${ERROR:-rate-limited}"

	install_key "$TMPKEY"
	return 0
}

# Effective system_hostname, lowercased without quotes: the last -s wins, then
# the apnscp-vars.yml left in /root, then the one that ships with the panel
hostname_setting() {
	local VAR VALUE="" FOUND=0 VARS_FILE
	VARS_FILE="/root/$(basename "${APNSCP_VARS_FILE}")"
	[[ -f "$VARS_FILE" ]] || VARS_FILE="$APNSCP_VARS_FILE"
	for VAR in "${EXTRA_VARS[@]}"; do
		if [[ $VAR == system_hostname=* ]]; then
			VALUE=${VAR#*=}
			FOUND=1
		fi
	done
	if [[ $FOUND -eq 0 && -f "$VARS_FILE" ]]; then
		VALUE=$(sed -n 's/^system_hostname:[[:space:]]*//p' "$VARS_FILE" | tail -n 1)
	fi
	VALUE=$(sed -e 's/^#.*$//' -e 's/[[:space:]]#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
		-e "s/^[\"']\(.*\)[\"']\$/\1/" <<< "$VALUE")
	echo "${VALUE,,}"
}

# system_hostname is "auto" or empty: derive it from $DNS_URL
is_auto_hostname() {
	local VALUE
	VALUE=$(hostname_setting)
	[[ "$VALUE" == "auto" ]]
}

# Same as passing -s system_hostname=VALUE, replacing any given before
set_hostname() {
	local VAR
	local -a VARS=()
	for VAR in "${EXTRA_VARS[@]}"; do
		[[ $VAR == system_hostname=* ]] || VARS+=("$VAR")
	done
	EXTRA_VARS=("${VARS[@]}" "system_hostname=$1")
}

clear_auto_hostname() {
	[[ "$(hostname_setting)" == "auto" ]] && set_hostname ""
	return 0
}

# POST $DNS_URL over one address family, -4 or -6, with the license as client
# certificate. The reply is left in $2, the HTTP status is echoed.
claim_hostname() {
	# HTTP/1.1: the client certificate is requested through renegotiation
	curl -sS "$1" --http1.1 -X POST -A "$KEY_UA" --connect-timeout 10 --max-time 60 \
		--cacert "$DNS_CA" --cert "$LICENSE_KEY" -w '%{http_code}' -o "$2" "$DNS_URL" 2> /dev/null
}

# Hostname named in the reply $1, nothing unless it is well-formed
reply_hostname() {
	local NAME
	NAME=$(grep -oE '"hostname"[[:space:]]*:[[:space:]]*"[^"]+"' "$1" | head -n 1 | cut -d'"' -f4) || true
	[[ $NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] && echo "$NAME"
	return 0
}

reply_reason() {
	local REASON
	REASON=$(head -c 200 "$2" | head -n 1 | tr -cd '[:alnum:][:space:].,:_-') || true
	echo "($1) ${REASON:-no reason given}"
}

# Server is on IPv6 as well: claim hostname $1 again over it
request_hostname_ipv6() {
	local NAME=$1 TMP=$2 CODE ATTEMPT

	for ATTEMPT in 1 2 3; do
		[[ $ATTEMPT -gt 1 ]] && sleep 10
		# no way out over IPv6: the A record is all there is to publish
		CODE=$(claim_hostname -6 "$TMP") || return 0
		if [[ $CODE == 200 ]]; then
			if [[ "$(reply_hostname "$TMP")" == "$NAME" ]]; then
				echo -e "${GREEN}IPv6 address added:${EMODE} ${BOLD}${NAME}${EMODE}"
			else
				echo -e "${BOLD}NOTE:${EMODE} ${NAME} is without an IPv6 address: unexpected reply"
			fi
			return 0
		fi
		[[ $CODE == 429 || $CODE == 502 || $CODE == 503 ]] || break
	done
	echo -e "${BOLD}NOTE:${EMODE} ${NAME} is without an IPv6 address: $(reply_reason "$CODE" "$TMP")"
	return 0
}

# Claim a trial hostname beneath panel.dev
request_hostname() {
	local TMP CODE STATUS NAME REASON="" ATTEMPT

	if [[ ! -f "$LICENSE_KEY" || ! -f "$DNS_CA" ]] || ! command -v curl > /dev/null 2>&1 || ! TMP=$(mktemp); then
		clear_auto_hostname
		return 0
	fi

	echo "Requesting panel.dev hostname..."
	for ATTEMPT in 1 2 3; do
		[[ $ATTEMPT -gt 1 ]] && sleep 10
		STATUS=0
		# IPv4 first: a name is not handed out without an A record
		CODE=$(claim_hostname -4 "$TMP") || STATUS=$?
		if [[ $STATUS -ne 0 ]]; then
			REASON="unable to reach $DNS_URL over IPv4 (curl exit $STATUS)"
			continue
		fi
		if [[ $CODE == 200 ]]; then
			NAME=$(reply_hostname "$TMP")
			if [[ -z "$NAME" ]]; then
				rm -f "$TMP"
				echo -e "${BOLD}NOTE:${EMODE} panel.dev hostname unavailable: unexpected reply"
				clear_auto_hostname
				return 0
			fi
			set_hostname "$NAME"
			echo -e "${GREEN}Hostname assigned:${EMODE} ${BOLD}${NAME}${EMODE}"
			# a reply that accounts for IPv6 keeps a record per address family,
			# one that does not would move the name off IPv4
			if grep -q '"ip6"' "$TMP"; then
				request_hostname_ipv6 "$NAME" "$TMP"
			fi
			rm -f "$TMP"
			return 0
		fi
		REASON=$(reply_reason "$CODE" "$TMP")
		# anything but rate-limited or DNS temporarily unavailable is final
		[[ $CODE == 429 || $CODE == 502 || $CODE == 503 ]] || break
	done
	rm -f "$TMP"
	echo -e "${BOLD}NOTE:${EMODE} panel.dev hostname unavailable: ${REASON}"
	echo "Continuing with the current hostname, $(hostname 2> /dev/null || echo unknown)"
	clear_auto_hostname
	return 0
}

install_key() {
	KEY=$1
	[[ -f $KEY ]] || fatal "License key ${KEY} does not exist"
	[[ -f $LICENSE_KEY ]] && mv -f ${LICENSE_KEY}{,.old}
	mkdir -p "$(dirname "$LICENSE_KEY")"
	cp "$KEY" "$LICENSE_KEY"
	return 0
}

install() {
	local PACKAGES=(rsyslog gawk git nano screen iputils)
	#
	if is_7; then
		PACKAGES+=(libselinux-python yum-plugin priorities yum-plugin-fastestmirror yum-utils python-pip python-netaddr)
	else
		PACKAGES+=(python3-jmespath python3-libselinux python3-pip python3-netaddr glibc-langpack-en)
	fi
	if ! is_os redhat; then
		install_yum_pkg epel-release
	else
		rpm -Uhv "$RHEL_EPEL_URL" || true
	fi
	install_yum_pkg "${PACKAGES[@]}"
	install_apnscp_rpm
	install_dev
	install_mitogen
	is_auto_hostname && request_hostname
	if is_7 || is_8; then
		# Fetch from apnscp repo
		install_yum_pkg ansible
	else
		install_yum_pkg ansible-core ansible-collection-ansible-posix ansible-collection-community-general
	fi
	# Conflicts with libcurl-devel
	if ! is_8; then
		rpm -e libcurl-minimal 2> /dev/null || true
	else
		dnf install -y libcurl --allowerasing || true
	fi
	yum remove -qy httpd nginx 'php*'
	systemctl enable --now rsyslog || (rm -rf "$APNSCP_HOME" && fatal "OS image is faulty. systemd cannot be accessed. Reboot server, then restart installation.")

	pushd "$APNSCP_HOME"/resources/playbooks > /dev/null
	! is_7 && ! is_8 && dnf install -y panel-ansible-collections
	popd > /dev/null

	echo "Switching to stage 2 bootstrapper..."
	echo ""
	sleep 1
	set_vars
	prompt_edit && save_exit
	pushd "$APNSCP_HOME"/resources/playbooks
	trap 'fatal "Stage 2 bootstrap failed\nRun '\''$BOOTSTRAP_COMMAND'\'' to resume"' EXIT

	PLUGINDIR="$(mitogen_path)"
	if [[ -z "${ANSIBLE_STRATEGY:-}" && -n "$PLUGINDIR" ]]; then
		ANSIBLE_STRATEGY="mitogen_linear"
	fi
	export TMPDIR=/var/tmp ANSIBLE_STRATEGY=${ANSIBLE_STRATEGY:-linear} ANSIBLE_STRATEGY_PLUGINS=${ANSIBLE_STRATEGY_PLUGINS:-$PLUGINDIR}

	eval "$BOOTSTRAP_COMMAND"
	trap - EXIT
}

install_apnscp_rpm() {
	rpm -ihv --force "$APNSCP_YUM"
}

install_dev() {
	pushd "$APNSCP_HOME"
	if test "$RELEASE" == ""; then
		git init
		git remote add origin "$APNSCP_REPO"
		git fetch --tags
		# Provide commit history for EDGE to revert back to last tagged release after install
		# "git describe" fails to find divergence without
		if [[ "$(as_major)" != "7" ]]; then
			( set -euo pipefail
			  git fetch --shallow-since="$(git for-each-ref --sort=taggerdate --format '%(tag) %(creatordate:format:%s)' refs/tags | grep '^v' | tail -n 2 | head -n 1 | cut -d' ' -f2 || echo '3 months ago')"
			)
		else
			# Incremental deepening is broken in CentOS 7.x
			git fetch --depth=100
		fi
		git checkout master
		# Switch back after .44
		# git checkout "$(git for-each-ref --sort=taggerdate --format '%(tag)' refs/tags | grep '^v' | tail -n 1)"
	else
		git clone --bare --depth=1 --branch "$RELEASE" "$APNSCP_REPO" .git
		git config --unset core.bare
		git reset --hard
	fi
	git submodule update --init --recursive --remote
	[[ -f "$APNSCP_HOME"/build/set-repo-user.sh ]] && "$APNSCP_HOME"/build/set-repo-user.sh
	pushd "$APNSCP_HOME"/config
	find . -type f -iname '*.dist' | while read -r file ; do cp "$file" "${file%.dist}" ; done
	popd
}

MODE=""

while getopts "hs:k:t" opt ; do
	case $opt in
		"s")
			if [[ ! $OPTARG =~ ^[a-z]{1,}[a-z_0-9]{1,}=.+$ ]] ; then
				echo -e \
						"Invalid argument ${OPTARG} - pass as key=val\n" \
						"Yaml must be doubly escaped with \"\" and ''\n" \
						"\n" \
						"Examples:\n" \
						"-s apnscp_admin_email=me@apnscp.com -s apnscp_admin_password=superinsecure\n" \
						"-s ssl_certificates=\\"['apnscp.com','someotherdomain.com']\\"\n" \
						"-s watchdog_load_threshold=\"'{{ ansible_processor_count * 15 }}'\"\n"
				exit
			fi
			EXTRA_VARS+=("$OPTARG")
		;;

		"h")
			echo -e "${BOLD}Usage${EMODE}: $(basename "$0") [-s OPTION=VALUE...] [-k KEYFILE] | <ACTIVATION KEY>\n"
			echo "Install ApisCP release. Either a key file in PEM format required (license.pem)"
			echo "or if a fresh license activated, the license key necessary"
			exit 1
		;;
		"k")
			KEY=$OPTARG
			[[ ${OPTARG:0:1} != "/" ]] && KEY=$PWD/$KEY
			install_key "$(realpath "$OPTARG")"
			MODE=install
		;;
		"t")
			# Same as trial
			MODE="install"
		;;
		\?)
			fatal "Incomplete or unknown option \`$opt'"
		;;
	esac
done
shift $((OPTIND-1))

set_selinux_context_types
force_upgrade

if [[ "$MODE" != "install" ]]; then
	[[ $# != 0 ]] && activate_key "$1" "${2:-}"
	[[ $# == 0 ]] && fetch_license
fi

install
