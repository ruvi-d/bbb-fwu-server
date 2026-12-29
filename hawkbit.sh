#!/usr/bin/env bash
# Runs the hawkBit server for the BBB OTA lab. See README.md.
#
#   ./hawkbit.sh init         create .env with random passwords and token (once)
#   ./hawkbit.sh up           start (or update) the containers, then configure
#   ./hawkbit.sh restart      down, then up (keeps the volumes)
#   ./hawkbit.sh configure    (again) set up the tenant and the software model
#   ./hawkbit.sh status       containers, and whether DDI answers on the device link
#   ./hawkbit.sh local-conf   print the HOCKEY_HAWKBIT_* lines for yocto local.conf
#   ./hawkbit.sh logs [svc]   follow the logs
#   ./hawkbit.sh down         stop and remove the containers (keeps the volumes)
#   ./hawkbit.sh purge [-y]   down, and delete the volumes: database and artifacts
#
# No root needed (docker group). The device link (DEVICE_IP, quick-dhcp-server's
# LINK_IP) must be up before "up" and "restart".
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$DIR/.env"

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
	set +a
	MGMT="http://127.0.0.1:${ADMIN_API_PORT}"
	DDI="http://${DEVICE_IP}:${DEVICE_PORT}"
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

# Device link: quick-dhcp-server's LINK_IP. DDI is published here only.
DEVICE_IP=10.0.0.1
DEVICE_PORT=80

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
# Gateway token shared by all devices (HOCKEY_HAWKBIT_GATEWAY_TOKEN).
HAWKBIT_GATEWAY_TOKEN=$(rand 40)
EOF
	echo "Wrote $ENV_FILE (mode 600). Next: ./hawkbit.sh up"
}

check_device_ip() {
	if ! ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$DEVICE_IP"; then
		die "$DEVICE_IP is not on any interface: start quick-dhcp-server first (sudo ./setup.sh start <iface>)"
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
	require_cmds docker curl jq ip
	load_env
	check_device_ip
	compose up -d
	wait_ready
	cmd_configure
}

# Recreates the containers, so changes to .env, docker-compose.yml and the nginx
# template all take effect. Checks what "up" needs first, so that a missing device
# link doesn't leave a running server stopped.
cmd_restart() {
	require_cmds docker curl jq ip
	load_env
	check_device_ip
	cmd_down
	cmd_up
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

	echo "Tenant ${HAWKBIT_TENANT}: gateway token on, polling ${HAWKBIT_POLLING_TIME} (overdue ${HAWKBIT_POLLING_OVERDUE_TIME})"
	jq -n --arg token "$HAWKBIT_GATEWAY_TOKEN" \
		--arg poll "$HAWKBIT_POLLING_TIME" --arg overdue "$HAWKBIT_POLLING_OVERDUE_TIME" '{
			"authentication.gatewaytoken.enabled": true,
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
		die "this server has the old module type os-bootloader (now: full): run ./hawkbit.sh purge, then up"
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
	local code
	code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 "$DDI/" || true)"
	echo "Device link $DDI/: HTTP $code (404 expected: only /{tenant}/controller/ is served there)"
	code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -u "admin:${HAWKBIT_ADMIN_PASSWORD}" "$MGMT/rest/v1/system/configs" || true)"
	echo "Management API $MGMT: HTTP $code (200 expected)"
	echo "UI: http://127.0.0.1:${ADMIN_UI_PORT}  (admin / HAWKBIT_ADMIN_PASSWORD in .env)"
}

cmd_local_conf() {
	load_env
	cat <<EOF
# hawkBit (bbb-fwu-server). Plain HTTP on the lab device link.
HOCKEY_HAWKBIT_URL = "http://${DEVICE_IP}$( [[ "$DEVICE_PORT" == 80 ]] || echo ":$DEVICE_PORT")"
HOCKEY_HAWKBIT_TENANT = "${HAWKBIT_TENANT}"
HOCKEY_HAWKBIT_GATEWAY_TOKEN = "${HAWKBIT_GATEWAY_TOKEN}"
EOF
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
# Keeps .env. -y skips the confirmation.
cmd_purge() {
	local answer=""
	case "${1:-}" in
	-y | --yes) answer=yes ;;
	"") ;;
	*) die "purge: unknown option: $1" ;;
	esac
	load_env
	if [[ "$answer" != yes ]]; then
		echo "This deletes the hawkBit database and all uploaded artifacts, for good (.env is kept)."
		read -r -p "Type 'yes' to continue: " answer || true
		[[ "$answer" == yes ]] || die "purge: aborted, nothing deleted"
	fi
	compose down --volumes
}

case "${1:-}" in
init) cmd_init ;;
up) cmd_up ;;
restart) cmd_restart ;;
configure) cmd_configure ;;
status) cmd_status ;;
local-conf) cmd_local_conf ;;
logs) shift; cmd_logs "$@" ;;
down) cmd_down ;;
purge) shift; cmd_purge "$@" ;;
*) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
