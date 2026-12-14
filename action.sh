#!/usr/bin/env bash
# Entry point of the GitHub Action: copy the WARs to the Tomcat host over SSH and run
# tomcat-zero-downtime-deploy.sh there. Inputs arrive as INPUT_* environment variables (see action.yml).
set -eu
: "${INPUT_WARS:?}" "${INPUT_HOST:?}" "${INPUT_USER:?}" "${INPUT_SSH_KEY:?}" "${INPUT_KNOWN_HOSTS:?}" "${INPUT_BASE:?}"
HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
( umask 077; printf '%s\n' "$INPUT_SSH_KEY" > "$TMP/key"; printf '%s\n' "$INPUT_KNOWN_HOSTS" > "$TMP/known_hosts" )
# the host key is pinned by the caller: no trust-on-first-use
OPTS=(-i "$TMP/key" -o UserKnownHostsFile="$TMP/known_hosts" -o StrictHostKeyChecking=yes -o BatchMode=yes)
DEST=$INPUT_USER@$INPUT_HOST; PORT=${INPUT_PORT:-22}

ARGS=(--base "$INPUT_BASE")
[ -n "${INPUT_APPS:-}" ] && ARGS+=(--apps "$INPUT_APPS")
[ -n "${INPUT_URL:-}" ] && ARGS+=(--url "$INPUT_URL")
[ -n "${INPUT_KEEP:-}" ] && ARGS+=(--keep "$INPUT_KEEP")
[ -n "${INPUT_TIMEOUT:-}" ] && ARGS+=(--timeout "$INPUT_TIMEOUT")
[ -n "${INPUT_TOMCAT_HOST:-}" ] && ARGS+=(--host "$INPUT_TOMCAT_HOST")
[ -n "${INPUT_LOG:-}" ] && ARGS+=(--log "$INPUT_LOG")
while IFS= read -r line; do [ -n "$line" ] && ARGS+=(--smoke "$line"); done <<< "${INPUT_SMOKE:-}"

# a world-readable stage directory, so the Tomcat user can read the WARs when sudo-user is set
STAGE=$(ssh "${OPTS[@]}" -p "$PORT" "$DEST" 'd=$(mktemp -d) && chmod 755 "$d" && echo "$d"')
# shellcheck disable=SC2086  # wars is a whitespace-separated list and may contain globs
scp -q "${OPTS[@]}" -P "$PORT" $INPUT_WARS "$DEST:$STAGE/"
for w in $INPUT_WARS; do ARGS+=("$STAGE/$(basename "$w")"); done

RUN=bash
[ -n "${INPUT_SUDO_USER:-}" ] && RUN="sudo -n -u $(printf %q "$INPUT_SUDO_USER") bash"
rc=0
ssh "${OPTS[@]}" -p "$PORT" "$DEST" "$RUN -s -- $(printf '%q ' "${ARGS[@]}")" < "$HERE/tomcat-zero-downtime-deploy.sh" || rc=$?
ssh "${OPTS[@]}" -p "$PORT" "$DEST" "rm -rf $(printf %q "$STAGE")" || true
exit $rc
