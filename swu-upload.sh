#!/usr/bin/env bash
# Uploads one signed and encrypted .swu bundle to hawkBit through the
# Management API, ready for CI:
#   1. create a software module (type from the file name: hockey-update-os-*
#      -> os, hockey-update-full-* -> full);
#   2. upload the .swu as its only artifact (hawkBit checks the SHA-256);
#   3. create a distribution set (type hockey-ota) holding just that module;
#   4. optionally assign the set to targets.
#
# Usage: swu-upload.sh --version <HOCKEY_OTA_VERSION> [options] <bundle.swu>
#   --version V        version of the module and set (the image's HOCKEY_OTA_VERSION)
#   --type T           os | full (default: from the file name)
#   --name N           module and set name (default: hockey-update-os or hockey-update-full)
#   --description D    free text for the module and the set
#   --assign ID        assign the new set to target ID (repeatable), e.g. bbb-d05fb8fe11d9
#   --action-type T    forced (default) or soft; both install at once on the device.
#                      Never use maintenance windows (see README.md)
#
# A symlink (the deploy folder's hockey-update-os-beaglebone-yocto.swu) is
# resolved, so hawkBit gets the timestamped file name, which must end in .swu.
#
# Server and credentials come from the environment, else from .env next to
# this script:
#   HAWKBIT_MGMT_URL                 default http://127.0.0.1:$ADMIN_API_PORT
#   HAWKBIT_USER, HAWKBIT_PASSWORD   default ci / HAWKBIT_CI_PASSWORD (upload only)
#   HAWKBIT_ASSIGN_USER, HAWKBIT_ASSIGN_PASSWORD
#                                    for --assign; default admin / HAWKBIT_ADMIN_PASSWORD
#                                    (the ci user may not assign)
# Prints the distribution set id on stdout, also if --assign then fails.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "swu-upload.sh: $*" >&2; exit 1; }
usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

for c in curl jq sha256sum; do
	command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
done

VERSION="" TYPE="" NAME="" DESC="" ACTION_TYPE=forced FILE=""
ASSIGN=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--version) VERSION="${2:?}"; shift 2 ;;
	--type) TYPE="${2:?}"; shift 2 ;;
	--name) NAME="${2:?}"; shift 2 ;;
	--description) DESC="${2:?}"; shift 2 ;;
	--assign) ASSIGN+=("${2:?}"); shift 2 ;;
	--action-type) ACTION_TYPE="${2:?}"; shift 2 ;;
	-h | --help) usage ;;
	-*) die "unknown option $1" ;;
	*) [[ -z "$FILE" ]] || die "only one bundle per call"; FILE="$1"; shift ;;
	esac
done
[[ -n "$FILE" && -n "$VERSION" ]] || usage
[[ -f "$FILE" ]] || die "no such file: $FILE"
FILE="$(readlink -f "$FILE")"
BASE="$(basename "$FILE")"
[[ "$BASE" == *.swu ]] || die "$BASE: the artifact name must end in .swu (the device skips anything else)"

case "$BASE" in
hockey-update-os-*) : "${TYPE:=os}" "${NAME:=hockey-update-os}" ;;
hockey-update-full-*) : "${TYPE:=full}" "${NAME:=hockey-update-full}" ;;
*) [[ -n "$TYPE" && -n "$NAME" ]] || die "$BASE: unknown bundle name, give --type and --name" ;;
esac
case "$TYPE" in os | full) ;; *) die "--type must be os or full" ;; esac
case "$ACTION_TYPE" in forced | soft) ;; *) die "--action-type must be forced or soft" ;; esac

if [[ -f "$DIR/.env" ]]; then
	# Only fill in what the environment doesn't set.
	eval "$(set -a; . "$DIR/.env"; set +a
		printf 'ENV_ADMIN_API_PORT=%q ENV_CI_PW=%q ENV_ADMIN_PW=%q\n' \
			"$ADMIN_API_PORT" "$HAWKBIT_CI_PASSWORD" "$HAWKBIT_ADMIN_PASSWORD")"
fi
MGMT="${HAWKBIT_MGMT_URL:-http://127.0.0.1:${ENV_ADMIN_API_PORT:-8080}}"
USER_="${HAWKBIT_USER:-ci}"
PASS_="${HAWKBIT_PASSWORD:-${ENV_CI_PW:-}}"
[[ -n "$PASS_" ]] || die "no credentials: set HAWKBIT_USER and HAWKBIT_PASSWORD"

# api <user> <password> <method> <path> [curl args...]
api() {
	local u="$1" p="$2" m="$3" path="$4" out
	shift 4
	if ! out="$(curl -sS --fail-with-body -u "$u:$p" -X "$m" -H 'Accept: application/json' "$@" "$MGMT$path")"; then
		echo "$out" | jq -r '.message // .errorCode // .' 2>/dev/null >&2 || echo "$out" >&2
		return 1
	fi
	printf '%s' "$out"
}
json_post() { # json_post <path> <json>, as the upload user
	api "$USER_" "$PASS_" POST "$1" -H 'Content-Type: application/json' --data-binary "$2"
}

DESC="${DESC:-$BASE}"
SHA256="$(sha256sum "$FILE" | cut -d' ' -f1)"
SM_ID=""
cleanup() {
	# A module without its artifact (or without a set) is useless: remove it.
	[[ -n "$SM_ID" ]] || return 0
	if api "$USER_" "$PASS_" DELETE "/rest/v1/softwaremodules/$SM_ID" >/dev/null 2>&1; then
		echo "Removed software module $SM_ID after the failure" >&2
	else
		echo "Could not remove software module $SM_ID: delete it before retrying" >&2
	fi
}
# On EXIT, so that it also runs after Ctrl-C or a cancelled CI job.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Software module $NAME $VERSION ($TYPE)" >&2
SM_ID="$(json_post /rest/v1/softwaremodules "$(jq -n --arg n "$NAME" --arg v "$VERSION" --arg t "$TYPE" --arg d "$DESC" \
	'[{name: $n, version: $v, type: $t, vendor: "hockey", description: $d}]')" | jq -r '.[0].id')" ||
	{ SM_ID=""; die "could not create the software module (does $NAME $VERSION exist already? A deleted module that an action used is only soft-deleted and keeps its name and version: build with a new version)"; }

echo "Uploading $BASE ($(du -h "$FILE" | cut -f1), sha256 $SHA256)" >&2
api "$USER_" "$PASS_" POST "/rest/v1/softwaremodules/$SM_ID/artifacts" \
	-F "file=@$FILE;type=application/octet-stream" --form-string "filename=$BASE" \
	--form-string "sha256sum=$SHA256" >/dev/null

echo "Distribution set $NAME $VERSION" >&2
DS_ID="$(json_post /rest/v1/distributionsets "$(jq -n --arg n "$NAME" --arg v "$VERSION" --arg d "$DESC" --argjson sm "$SM_ID" \
	'[{name: $n, version: $v, type: "hockey-ota", description: $d, modules: [{id: $sm}]}]')" | jq -r '.[0].id')"
SM_ID="" # done: keep the module from here on
echo "$DS_ID"

if [[ ${#ASSIGN[@]} -gt 0 ]]; then
	AU="${HAWKBIT_ASSIGN_USER:-admin}"
	AP="${HAWKBIT_ASSIGN_PASSWORD:-${ENV_ADMIN_PW:-}}"
	[[ -n "$AP" ]] || die "set $DS_ID is uploaded, but there are no credentials for --assign (HAWKBIT_ASSIGN_USER/PASSWORD)"
	body="$(printf '%s\n' "${ASSIGN[@]}" | jq -R . | jq -s --arg t "$ACTION_TYPE" 'map({id: ., type: $t})')"
	res="$(api "$AU" "$AP" POST "/rest/v1/distributionsets/$DS_ID/assignedTargets" \
		-H 'Content-Type: application/json' --data-binary "$body")" ||
		die "set $DS_ID is uploaded, but assigning it failed: assign it in the UI"
	echo "Assigned to ${ASSIGN[*]} ($ACTION_TYPE): $(jq -c '{assigned, alreadyAssigned, total}' <<<"$res")" >&2
fi
