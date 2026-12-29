#!/usr/bin/env bash
# Runs the hawkBit server for the BBB OTA lab. See README.md.
#
#   ./hawkbit.sh init               create .env with random passwords and token (once)
#   ./hawkbit.sh up <iface>         start (or update) the containers, then configure
#   ./hawkbit.sh restart <iface>    down, then up (keeps the volumes)
#   ./hawkbit.sh configure          (again) set up the tenant and the software model
#   ./hawkbit.sh status             containers, and whether DDI answers on the device link
#   ./hawkbit.sh enroll <ip> [-y]   give the board at <ip> its own certificate, over SSH
#   ./hawkbit.sh devices            list the boards, and which have a certificate
#   ./hawkbit.sh revoke <id>        refuse a board's certificate from now on
#   ./hawkbit.sh sign-csr <id> <f>  sign a certificate request yourself, instead of enroll
#   ./hawkbit.sh local-conf         print the HOCKEY_HAWKBIT_* lines for yocto local.conf
#   ./hawkbit.sh ca-cert            print the CA certificate the boards need (hawkbit-ca.pem)
#   ./hawkbit.sh logs [svc]         follow the logs
#   ./hawkbit.sh down               stop and remove the containers (keeps the volumes)
#   ./hawkbit.sh purge [-y]         down, and delete the volumes: database and artifacts
#
# <iface> is the network interface the boards are on (see "ip -br -4 addr"). It
# must already have an IPv4 address: the device API is published there.
# No root needed (docker group).
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$DIR/.env"

# TLS on the device link. The CA is what the boards trust: it is made once, and
# replacing it locks out every board until it gets an image with the new one.
# Only $TLS_DIR/server is mounted in the proxy, never the CA key.
TLS_DIR="$DIR/tls"
CA_CERT="$TLS_DIR/ca/ca.cert.pem"
CA_KEY="$TLS_DIR/ca/ca.key.pem"
SERVER_CERT="$TLS_DIR/server/server.cert.pem"
SERVER_KEY="$TLS_DIR/server/server.key.pem"
CA_DAYS=3650
SERVER_DAYS=825
# The other direction: the CA that issues each board's own certificate, which the
# proxy checks. The proxy gets a copy of the CA certificate, and the list of revoked
# serial numbers, in $TLS_DIR/server.
DEVICE_CA_DIR="$TLS_DIR/device-ca"
DEVICE_CA_CERT="$DEVICE_CA_DIR/ca.cert.pem"
DEVICE_CA_KEY="$DEVICE_CA_DIR/ca.key.pem"
# One file per certificate, <controller ID>_<serial>.pem. Revoking one moves it.
DEVICE_ISSUED_DIR="$DEVICE_CA_DIR/issued"
DEVICE_REVOKED_DIR="$DEVICE_CA_DIR/revoked"
PROXY_DEVICE_CA="$TLS_DIR/server/device-ca.cert.pem"
PROXY_REVOKED="$TLS_DIR/server/revoked.conf"
DEVICE_CA_DAYS=7300
DEVICE_DAYS=3650
# "up" replaces a server certificate with fewer days left than this.
RENEW_DAYS=90

die() { echo "hawkbit.sh: $*" >&2; exit 1; }

require_cmds() {
	local c
	for c in "$@"; do
		command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
	done
}

rand() { # rand <length>: alphanumeric, safe in JSON, URLs and shell
	LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$1"
}

load_env() {
	[[ -f "$ENV_FILE" ]] || die "no .env: run ./hawkbit.sh init first"
	set -a
	# shellcheck source=/dev/null
	. "$ENV_FILE"
	# Not in .env files made before TLS.
	DEVICE_TLS_PORT="${DEVICE_TLS_PORT:-443}"
	# Not in .env files made before mutual TLS: their boards may only have the token.
	DEVICE_AUTH="${DEVICE_AUTH:-both}"
	# nginx's ssl_verify_client.
	case "$DEVICE_AUTH" in
	both) DEVICE_VERIFY_CLIENT=optional ;;
	mtls) DEVICE_VERIFY_CLIENT=on ;;
	*) die "DEVICE_AUTH in .env must be both or mtls, not '$DEVICE_AUTH'" ;;
	esac
	set +a
	find_device_ca_fp
	MGMT="http://127.0.0.1:${ADMIN_API_PORT}"
}

# The device CA's fingerprint: the proxy sends it to hawkBit as the authority that
# vouches for a board's ID, and hawkBit is told to trust it. Empty if there is no CA yet.
find_device_ca_fp() {
	DEVICE_CA_FP=""
	if [[ -e "$DEVICE_CA_CERT" ]]; then
		DEVICE_CA_FP="$(openssl x509 -in "$DEVICE_CA_CERT" -noout -fingerprint -sha256 | cut -d= -f2)"
	fi
	export DEVICE_CA_FP
}

compose() { docker compose --project-directory "$DIR" "$@"; }

cmd_init() {
	if [[ -f "$ENV_FILE" ]]; then
		echo ".env exists, keeping it. To start over, run ./hawkbit.sh purge BEFORE deleting it: the database volume keeps the old DB_PASSWORD, so hawkBit can't log in with a new one."
		return 0
	fi
	umask 077
	cat >"$ENV_FILE" <<EOF
# Settings and secrets for docker-compose.yml and hawkbit.sh. Made by
# "./hawkbit.sh init"; never commit this file.

# hawkBit release (all hawkbit/* images). See README.md before changing it.
HAWKBIT_VERSION=1.2.2
HAWKBIT_TENANT=DEFAULT

# HTTPS port of the device API (DDI), on the address of the interface given to "up".
DEVICE_TLS_PORT=443
# HTTP port on the same address. It only redirects to HTTPS.
DEVICE_PORT=80

# How boards log in: "mtls", only with their own certificate (./hawkbit.sh enroll), or
# "both", also with the shared gateway token, while boards move to certificates.
DEVICE_AUTH=mtls

# Admin side, on 127.0.0.1 only.
ADMIN_API_PORT=8080
ADMIN_UI_PORT=8088

# Polling time the server hands to devices, and when a target counts as overdue.
HAWKBIT_POLLING_TIME=00:05:00
HAWKBIT_POLLING_OVERDUE_TIME=00:05:00

DB_PASSWORD=$(rand 32)
# User "admin" (TENANT_ADMIN): UI and Management API.
HAWKBIT_ADMIN_PASSWORD=$(rand 24)
# User "ci" (REPOSITORY_ADMIN): uploads from CI, see swu-upload.sh.
HAWKBIT_CI_PASSWORD=$(rand 24)
# Gateway token shared by all devices (HOCKEY_HAWKBIT_GATEWAY_TOKEN). Only accepted
# with DEVICE_AUTH=both.
HAWKBIT_GATEWAY_TOKEN=$(rand 40)
EOF
	echo "Wrote $ENV_FILE (mode 600). Next: ./hawkbit.sh up <iface>"
}

# find_device_ip <iface>: sets DEVICE_CIDR (address/prefix) and DEVICE_IP, which
# docker-compose.yml publishes DDI on, from the interface's first IPv4 address.
find_device_ip() {
	local iface="${1:-}"
	[[ -n "$iface" ]] || die "missing interface: ./hawkbit.sh up|restart <iface> (see: ip -br -4 addr)"
	ip link show dev "$iface" >/dev/null 2>&1 || die "no such interface: $iface"
	DEVICE_CIDR="$(ip -o -4 addr show dev "$iface" scope global | awk 'NR == 1 {print $4}')"
	[[ -n "$DEVICE_CIDR" ]] || die "$iface has no IPv4 address"
	export DEVICE_IP="${DEVICE_CIDR%/*}"
}

# device_addr <container port>: address:port that the running proxy publishes it
# on (8443 is HTTPS, 8080 HTTP); empty if it is not running.
device_addr() {
	compose port proxy "$1" 2>/dev/null || true
}

# make_ca <key> <cert> <days> <name>: a new self-signed CA.
make_ca() {
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -sha256 -days "$3" \
		-keyout "$1.tmp" -out "$2.tmp" -config <(printf '%s\n' \
			'[req]' 'prompt=no' 'distinguished_name=dn' 'x509_extensions=ext' \
			'[dn]' 'O=bbb-fwu-server' "CN=$4" \
			'[ext]' 'basicConstraints=critical,CA:TRUE,pathlen:0' \
			'keyUsage=critical,keyCertSign,cRLSign' 'subjectKeyIdentifier=hash') 2>/dev/null ||
		die "openssl could not create the CA"
	mv "$1.tmp" "$1"
	mv "$2.tmp" "$2"
	chmod 644 "$2"
}

# Creates the CA, unless there is one. Never replaces it.
ensure_ca() {
	if [[ -e "$CA_CERT" ]]; then
		openssl x509 -in "$CA_CERT" -noout -checkend $((365 * 86400)) >/dev/null ||
			echo "WARNING: the CA certificate ($CA_CERT) expires in less than a year. Boards need an image with a new one before that." >&2
		return 0
	fi
	if [[ -e "$CA_KEY" || -e "$SERVER_CERT" ]]; then
		die "$CA_CERT is missing, but there was a CA: restore tls/ca from a backup. To start over with a new CA, which locks out the boards until they get a new image, remove $TLS_DIR first"
	fi
	echo "Creating the CA for the device link (tls/ca)"
	make_ca "$CA_KEY" "$CA_CERT" "$CA_DAYS" "bbb-fwu-server device link CA"
}

# The same for the CA of the boards' own certificates, and what the proxy needs of it.
ensure_device_ca() {
	(umask 077 && mkdir -p "$DEVICE_ISSUED_DIR" "$DEVICE_REVOKED_DIR")
	if [[ ! -e "$DEVICE_CA_CERT" ]]; then
		if [[ -e "$DEVICE_CA_KEY" || -n "$(ls -A "$DEVICE_ISSUED_DIR")" ]]; then
			die "$DEVICE_CA_CERT is missing, but there was a CA: restore tls/device-ca from a backup. To start over, which means enrolling every board again, remove $DEVICE_CA_DIR first"
		fi
		echo "Creating the CA for the boards' certificates (tls/device-ca)"
		make_ca "$DEVICE_CA_KEY" "$DEVICE_CA_CERT" "$DEVICE_CA_DAYS" "bbb-fwu-server device CA"
	fi
	cp "$DEVICE_CA_CERT" "$PROXY_DEVICE_CA"
	[[ -e "$PROXY_REVOKED" ]] || : >"$PROXY_REVOKED"
	find_device_ca_fp
}

# Prints why the server certificate can't be used for DEVICE_IP; nothing if it can.
server_cert_problem() {
	if [[ ! -e "$SERVER_CERT" || ! -e "$SERVER_KEY" ]]; then
		echo "there is none"
	elif ! openssl x509 -in "$SERVER_CERT" -noout -checkend $((RENEW_DAYS * 86400)) >/dev/null; then
		echo "the old one has less than $RENEW_DAYS days left"
	elif ! openssl verify -CAfile "$CA_CERT" -purpose sslserver "$SERVER_CERT" >/dev/null 2>&1; then
		echo "the old one is not from this CA"
	elif ! openssl verify -CAfile "$CA_CERT" -verify_ip "$DEVICE_IP" "$SERVER_CERT" >/dev/null 2>&1; then
		echo "the old one is for another address"
	elif [[ "$(openssl x509 -in "$SERVER_CERT" -noout -pubkey)" != "$(openssl pkey -in "$SERVER_KEY" -pubout 2>/dev/null)" ]]; then
		echo "the old one does not match its key"
	fi
}

# Makes sure there is a CA, and a server certificate from it for DEVICE_IP. Sets
# CERT_ISSUED to 1 if the server certificate is new, so the proxy has to load it.
ensure_certs() {
	local why
	CERT_ISSUED=0
	(umask 077 && mkdir -p "$TLS_DIR/ca" "$TLS_DIR/server")
	ensure_ca
	ensure_device_ca
	why="$(server_cert_problem)"
	[[ -n "$why" ]] || return 0

	[[ -e "$CA_KEY" ]] || die "a new server certificate is needed ($why), but $CA_KEY is missing: bring it back from where it is kept"
	echo "Issuing a server certificate for $DEVICE_IP, $SERVER_DAYS days ($why)"
	openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -subj "/O=bbb-fwu-server/CN=$DEVICE_IP" \
		-keyout "$SERVER_KEY.tmp" 2>/dev/null |
		openssl x509 -req -sha256 -days "$SERVER_DAYS" -CA "$CA_CERT" -CAkey "$CA_KEY" \
			-set_serial "0x$(openssl rand -hex 16)" -out "$SERVER_CERT.tmp" -extfile <(printf '%s\n' \
				'basicConstraints=critical,CA:FALSE' \
				'keyUsage=critical,digitalSignature' \
				'extendedKeyUsage=serverAuth' \
				"subjectAltName=IP:$DEVICE_IP" \
				'subjectKeyIdentifier=hash' \
				'authorityKeyIdentifier=keyid') 2>/dev/null ||
		die "openssl could not issue the server certificate"
	mv "$SERVER_KEY.tmp" "$SERVER_KEY"
	mv "$SERVER_CERT.tmp" "$SERVER_CERT"
	why="$(server_cert_problem)"
	[[ -z "$why" ]] || die "the new server certificate is not usable: $why"
	CERT_ISSUED=1
}

check_id() {
	[[ "$1" =~ ^[a-z0-9][a-z0-9.-]{0,63}$ ]] ||
		die "not a controller ID: '$1' (lower-case letters, digits, dots and dashes, such as bbb-a0f6fd123456)"
}

# certs_of <id>: the files of its certificates that are not revoked, one per line.
certs_of() {
	find "$DEVICE_ISSUED_DIR" -name "$1_*.pem" 2>/dev/null | sort
}

# sign_csr <id>: signs the request on stdin and prints the certificate's file. The
# certificate always names <id>, whatever the request says.
sign_csr() {
	local id="$1" serial file
	[[ -e "$DEVICE_CA_CERT" ]] || die "no device CA yet: run ./hawkbit.sh up <iface> first"
	[[ -e "$DEVICE_CA_KEY" ]] || die "$DEVICE_CA_KEY is missing: bring it back from where it is kept"
	serial="$(openssl rand -hex 16)"
	file="$DEVICE_ISSUED_DIR/${id}_$serial.pem"
	openssl x509 -req -sha256 -days "$DEVICE_DAYS" -CA "$DEVICE_CA_CERT" -CAkey "$DEVICE_CA_KEY" \
		-set_serial "0x$serial" -set_subject "/O=bbb-fwu-server/CN=$id" -out "$file.tmp" -extfile <(printf '%s\n' \
			'basicConstraints=critical,CA:FALSE' \
			'keyUsage=critical,digitalSignature' \
			'extendedKeyUsage=clientAuth' \
			'subjectKeyIdentifier=hash' \
			'authorityKeyIdentifier=keyid') 2>/dev/null || {
		rm -f "$file.tmp"
		die "openssl could not sign the request for $id"
	}
	mv "$file.tmp" "$file"
	echo "$file"
}

# revoke_certs <file>...: the proxy refuses these certificates from now on.
revoke_certs() {
	local file
	for file in "$@"; do
		echo "$(openssl x509 -in "$file" -noout -serial | cut -d= -f2) 1; # $(basename "$file" .pem)" >>"$PROXY_REVOKED"
		mv "$file" "$DEVICE_REVOKED_DIR/"
	done
	if [[ -n "$(device_addr 8443)" ]]; then
		compose exec -T proxy nginx -s reload 2>/dev/null || die "revoked, but the proxy did not reload: run ./hawkbit.sh restart <iface>"
	fi
}

# api <method> <path> [curl args...]: Management API call as admin; prints the body,
# fails on HTTP >= 400.
api() {
	local method="$1" path="$2"
	shift 2
	curl -sS --fail-with-body -u "admin:${HAWKBIT_ADMIN_PASSWORD}" -X "$method" \
		-H 'Accept: application/json' "$@" "$MGMT$path"
}

wait_ready() {
	local i
	echo -n "Waiting for the Management API on $MGMT "
	for i in $(seq 1 90); do
		if api GET /rest/v1/system/configs -o /dev/null 2>/dev/null; then
			echo " ok"
			return 0
		fi
		echo -n "."
		sleep 2
	done
	echo
	die "hawkBit did not come up in 3 minutes: ./hawkbit.sh logs hawkbit"
}

cmd_up() {
	require_cmds docker curl jq ip openssl
	load_env
	find_device_ip "$@"
	echo "Device link: $1, $DEVICE_CIDR"
	ensure_certs
	compose up -d
	if [[ "$CERT_ISSUED" == 1 ]]; then
		# nginx reads the certificate only when it starts.
		compose up -d --no-deps --force-recreate proxy
	fi
	wait_ready
	cmd_configure
}

# Recreates the containers, so changes to .env, docker-compose.yml and the nginx
# template all take effect. Checks what "up" needs first, so that a missing device
# link doesn't leave a running server stopped.
cmd_restart() {
	require_cmds docker curl jq ip openssl
	load_env
	find_device_ip "$@"
	ensure_certs
	cmd_down
	cmd_up "$@"
}

auth_text() {
	case "$DEVICE_AUTH" in
	both) echo "their certificate or the gateway token (DEVICE_AUTH=both)" ;;
	mtls) echo "their certificate only (DEVICE_AUTH=mtls)" ;;
	esac
}

# Tenant configuration and software model. Idempotent: run it
# again after changing the token or polling times in .env.
#   software module types: os (built in: root filesystem only, hockey-update-os)
#                          full (root filesystem and bootloader, hockey-update-full)
#   distribution set type: hockey-ota, one module of either type (swu-upload.sh
#                          puts exactly one in each set); the tenant's default.
cmd_configure() {
	require_cmds curl jq
	load_env
	[[ -n "$DEVICE_CA_FP" ]] || die "no device CA yet: run ./hawkbit.sh up <iface> first"

	echo "Tenant ${HAWKBIT_TENANT}: boards log in with $(auth_text), polling ${HAWKBIT_POLLING_TIME} (overdue ${HAWKBIT_POLLING_OVERDUE_TIME})"
	jq -n --arg token "$HAWKBIT_GATEWAY_TOKEN" \
		--arg authority "$DEVICE_CA_FP" --argjson token_on "$([[ "$DEVICE_AUTH" == both ]] && echo true || echo false)" \
		--arg poll "$HAWKBIT_POLLING_TIME" --arg overdue "$HAWKBIT_POLLING_OVERDUE_TIME" '{
			"authentication.header.enabled": true,
			"authentication.header.authority": $authority,
			"authentication.gatewaytoken.enabled": $token_on,
			"authentication.gatewaytoken.key": $token,
			"authentication.targettoken.enabled": false,
			"pollingTime": $poll,
			"pollingOverdueTime": $overdue
		}' | api PUT /rest/v1/system/configs -H 'Content-Type: application/json' --data-binary @- >/dev/null

	local smtypes os_id full_id
	smtypes="$(api GET '/rest/v1/softwaremoduletypes?limit=100')"
	os_id="$(jq -r '.content[] | select(.key == "os") | .id' <<<"$smtypes")"
	[[ -n "$os_id" ]] || die "built-in software module type 'os' not found"
	# Older versions of this script called the type "full" os-bootloader.
	if jq -e 'any(.content[]; .key == "os-bootloader")' <<<"$smtypes" >/dev/null; then
		die "this server has the old module type os-bootloader (now: full): run ./hawkbit.sh purge, then up <iface>"
	fi
	full_id="$(jq -r '.content[] | select(.key == "full") | .id' <<<"$smtypes")"
	if [[ -z "$full_id" ]]; then
		echo "Creating software module type full"
		full_id="$(jq -n '[{
				key: "full", name: "OS + bootloader", maxAssignments: 1, minArtifacts: 1,
				description: "Root filesystem and bootloader (MLO, u-boot.img, boot.scr): hockey-update-full bundles. The bootloader is not A/B: roll out slowly."
			}]' | api POST /rest/v1/softwaremoduletypes -H 'Content-Type: application/json' --data-binary @- |
			jq -r '.[0].id')"
	fi

	local dstypes ds_id
	dstypes="$(api GET '/rest/v1/distributionsettypes?limit=100')"
	ds_id="$(jq -r '.content[] | select(.key == "hockey-ota") | .id' <<<"$dstypes")"
	if [[ -z "$ds_id" ]]; then
		echo "Creating distribution set type hockey-ota"
		ds_id="$(jq -n --argjson os "$os_id" --argjson full "$full_id" '[{
				key: "hockey-ota", name: "Hockey OTA",
				description: "One .swu bundle: one software module, of type os (rootfs only) or full.",
				optionalmodules: [{id: $os}, {id: $full}]
			}]' | api POST /rest/v1/distributionsettypes -H 'Content-Type: application/json' --data-binary @- |
			jq -r '.[0].id')"
	fi
	api PUT /rest/v1/system/configs/default.ds.type -H 'Content-Type: application/json' \
		--data-binary "{\"value\": $ds_id}" >/dev/null

	echo "Software module types: os (id $os_id), full (id $full_id); distribution set type hockey-ota (id $ds_id, default)"
}

cmd_status() {
	load_env
	compose ps
	echo
	local addr code expected="404 expected: only /{tenant}/controller/ is served there"
	[[ "$DEVICE_AUTH" == both ]] || expected="400 expected: no client certificate"
	addr="$(device_addr 8443)"
	if [[ -n "$addr" ]]; then
		code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 --cacert "$CA_CERT" "https://$addr/" || true)"
		echo "Device link https://$addr/: HTTP $code ($expected; 000: no connection, or a bad certificate)"
		echo "Server certificate: valid until $(openssl x509 -in "$SERVER_CERT" -noout -enddate | cut -d= -f2) (\"up\" renews it in the last $RENEW_DAYS days)"
		echo "Boards log in with $(auth_text)"
		addr="$(device_addr 8080)"
		code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "http://$addr/" || true)"
		echo "Device link http://$addr/: HTTP $code (308 expected: redirect to HTTPS)"
	else
		echo "Device link: the proxy is not running"
	fi
	code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -u "admin:${HAWKBIT_ADMIN_PASSWORD}" "$MGMT/rest/v1/system/configs" || true)"
	echo "Management API $MGMT: HTTP $code (200 expected)"
	echo "UI: http://127.0.0.1:${ADMIN_UI_PORT}  (admin / HAWKBIT_ADMIN_PASSWORD in .env)"
}

# On the board, the key and the certificate are one file, so that replacing them is
# one rename. It is on /data, which updates don't touch and both slots share.
BOARD_TLS_DIR=/data/hockey/tls

# Gives a board its own certificate. The board makes the key, which never leaves it.
# SWUpdate reads the file each time it connects, so nothing needs a restart.
cmd_enroll() {
	local addr="" yes="" arg id answer="" csr file old=()
	for arg in "$@"; do
		case "$arg" in
		-y | --yes) yes=1 ;;
		-*) die "enroll: unknown option: $arg" ;;
		*) [[ -z "$addr" ]] || die "enroll: one board at a time"; addr="$arg" ;;
		esac
	done
	[[ -n "$addr" ]] || die "missing address: ./hawkbit.sh enroll <board's IP address> [-y]"
	require_cmds docker openssl ssh
	load_env
	[[ -n "$DEVICE_CA_FP" ]] || die "no device CA yet: run ./hawkbit.sh up <iface> first"

	# The ID the board gives SWUpdate, from the same script.
	# shellcheck disable=SC2016 # for the board's shell to expand
	id="$(on_board "$addr" '
		. /etc/swupdate/conf.d/09-hockey-swupdate-args
		echo "${SWUPDATE_SURICATTA_ARGS#-i }"' </dev/null)" || die "could not ask $addr for its controller ID"
	[[ -n "$id" ]] || die "$addr has no hawkBit server set (HOCKEY_HAWKBIT_URL in its image)"
	check_id "$id"
	mapfile -t old < <(certs_of "$id")
	echo "$addr is $id"
	if [[ ${#old[@]} -gt 0 && -z "$yes" ]]; then
		read -r -p "It already has a certificate. Type 'yes' to replace it and revoke the old one: " answer || true
		[[ "$answer" == yes ]] || die "enroll: aborted, nothing changed"
	fi

	csr="$(on_board "$addr" "
		set -eu
		umask 077
		grep -q ' /data ' /proc/mounts || { echo '/data is not mounted' >&2; exit 1; }
		mkdir -p $BOARD_TLS_DIR
		cd $BOARD_TLS_DIR
		openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out key.new
		openssl req -new -key key.new -subj /CN=$id" </dev/null)" || die "$id could not make a key"
	file="$(sign_csr "$id" <<<"$csr")"
	on_board "$addr" "
		set -eu
		umask 077
		cd $BOARD_TLS_DIR
		cat >cert.new
		[ \"\$(openssl x509 -in cert.new -noout -pubkey)\" = \"\$(openssl pkey -in key.new -pubout)\" ]
		cat key.new cert.new >device.pem.new
		rm key.new cert.new
		sync
		mv device.pem.new device.pem
		sync" <"$file" || die "could not install the certificate on $id: enroll it again"
	echo "Enrolled $id, until $(openssl x509 -in "$file" -noout -enddate | cut -d= -f2)"
	if [[ ${#old[@]} -gt 0 ]]; then
		revoke_certs "${old[@]}"
		echo "Revoked its old certificate"
	fi
}

on_board() { # on_board <address> <command>
	ssh -o ConnectTimeout=10 "root@$1" "$2"
}

cmd_sign_csr() {
	[[ $# -eq 2 ]] || die "usage: ./hawkbit.sh sign-csr <controller ID> <request file>"
	check_id "$1"
	[[ -r "$2" ]] || die "can't read $2"
	local file
	file="$(sign_csr "$1" <"$2")"
	cat "$file"
}

cmd_revoke() {
	[[ $# -eq 1 ]] || die "usage: ./hawkbit.sh revoke <controller ID>"
	check_id "$1"
	load_env
	local certs=()
	mapfile -t certs < <(certs_of "$1")
	[[ ${#certs[@]} -gt 0 ]] || die "$1 has no certificate"
	revoke_certs "${certs[@]}"
	echo "Revoked ${#certs[@]} certificate(s) of $1"
	[[ "$DEVICE_AUTH" == mtls ]] || echo "It can still log in with the gateway token, until DEVICE_AUTH=mtls."
}

# Every board that hawkBit knows or that has a certificate.
cmd_devices() {
	require_cmds curl jq openssl
	load_env
	local targets id seen version cert file
	targets="$(api GET '/rest/v1/targets?limit=500')"
	printf '%-20s %-10s %-20s %s\n' "CONTROLLER ID" VERSION "LAST POLL" CERTIFICATE
	{
		jq -r '.content[].controllerId' <<<"$targets"
		find "$DEVICE_ISSUED_DIR" -name '*_*.pem' -printf '%f\n' 2>/dev/null | sed 's/_[^_]*$//'
	} | sort -u | while read -r id; do
		seen="$(jq -r --arg id "$id" '.content[] | select(.controllerId == $id) | .lastControllerRequestAt // empty | . / 1000 | floor' <<<"$targets")"
		if [[ -n "$seen" ]]; then seen="$(date -d "@$seen" '+%F %T')"; else seen=never; fi
		version="$(api GET "/rest/v1/targets/$(jq -rn --arg id "$id" '$id | @uri')/attributes" 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true)"
		cert="not enrolled"
		# More than one: an enrollment that failed half-way. The newest file counts.
		file="$(find "$DEVICE_ISSUED_DIR" -name "${id}_*.pem" -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)"
		[[ -z "$file" ]] || cert="until $(openssl x509 -in "$file" -noout -enddate | cut -d= -f2)"
		printf '%-20s %-10s %-20s %s\n' "$id" "${version:--}" "$seen" "$cert"
	done
}

cmd_local_conf() {
	load_env
	local addr
	addr="$(device_addr 8443)"
	[[ -n "$addr" ]] || die "the proxy is not running: run ./hawkbit.sh up <iface> first"
	cat <<EOF
# hawkBit (bbb-fwu-server). The CA certificate is the output of
# "./hawkbit.sh ca-cert", saved as hawkbit-ca.pem in the OTA keys folder.
HOCKEY_HAWKBIT_URL = "https://${addr%:443}"
HOCKEY_HAWKBIT_CAFILE = "\${HOCKEY_KEYS_DIR}/hawkbit-ca.pem"
HOCKEY_HAWKBIT_TENANT = "${HAWKBIT_TENANT}"
# Boards log in with their own certificate: ./hawkbit.sh enroll <ip>, for each board.
HOCKEY_HAWKBIT_MTLS = "1"
EOF
}

cmd_ca_cert() {
	[[ -e "$CA_CERT" ]] || die "no CA yet: run ./hawkbit.sh up <iface> first"
	cat "$CA_CERT"
}

cmd_logs() {
	load_env
	compose logs -f --tail=200 "$@"
}

cmd_down() {
	load_env
	compose down
}

# Deletes everything hawkBit knows: targets, history, software, uploaded bundles.
# Keeps .env, and tls/: the boards trust that CA. -y skips the confirmation.
cmd_purge() {
	local answer=""
	case "${1:-}" in
	-y | --yes) answer=yes ;;
	"") ;;
	*) die "purge: unknown option: $1" ;;
	esac
	load_env
	if [[ "$answer" != yes ]]; then
		echo "This deletes the hawkBit database and all uploaded artifacts, for good (.env and tls/ are kept)."
		read -r -p "Type 'yes' to continue: " answer || true
		[[ "$answer" == yes ]] || die "purge: aborted, nothing deleted"
	fi
	compose down --volumes
}

case "${1:-}" in
init) cmd_init ;;
up) shift; cmd_up "$@" ;;
restart) shift; cmd_restart "$@" ;;
configure) cmd_configure ;;
status) cmd_status ;;
enroll) shift; cmd_enroll "$@" ;;
devices) cmd_devices ;;
revoke) shift; cmd_revoke "$@" ;;
sign-csr) shift; cmd_sign_csr "$@" ;;
local-conf) cmd_local_conf ;;
ca-cert) cmd_ca_cert ;;
logs) shift; cmd_logs "$@" ;;
down) cmd_down ;;
purge) shift; cmd_purge "$@" ;;
*) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
