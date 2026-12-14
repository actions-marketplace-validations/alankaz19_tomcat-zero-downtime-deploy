#!/usr/bin/env bash
# tomcat-zero-downtime-deploy: zero-downtime WAR deploys with Tomcat parallel deployment.
#
# Usage (on the Tomcat host, as the user Tomcat runs as):
#   tomcat-zero-downtime-deploy.sh [options] app.war [more.war ...]
#
#   --base DIR      CATALINA_BASE (default: $CATALINA_BASE)
#   --apps DIR      where unpacked versions live; must be outside webapps/ (default: BASE/apps)
#   --url URL       base URL for smoke tests (default: http://127.0.0.1:8080)
#   --smoke NAME=PATH[,REGEX]
#                   smoke path and accepted HTTP status regex for the WAR called NAME.war
#                   (default: the context path, and ^([23][0-9][0-9]|401|403)$)
#   --keep N        undeployed old versions to keep on disk per app (default: 1)
#   --timeout SEC   how long to wait for Tomcat to start a version (default: 300)
#   --host NAME     Tomcat Host name (default: localhost)
#   --log FILE      Tomcat log to watch (default: BASE/logs/catalina.out, else today's catalina.<date>.log)
#
# For each WAR: unpack to APPS/<name>-<version>/, write conf/Catalina/<host>/<name>##<version>.xml
# pointing at it, wait for Tomcat to start it, run an HTTP smoke test. If that fails, delete the
# descriptor: Tomcat undeploys the new version and the old one never stopped serving (if Tomcat has
# already undeployed the old one, it is redeployed from its directory). If it passes, repoint
# APPS/<name>-current and prune old directories. An app that still lives in webapps/ is copied to
# APPS/ before its first versioned deploy, so that it can be brought back the same way. Requests without a session go to the newest
# version; requests with a session stay on the version that owns it until the session ends.
#
# Why descriptors and not <name>##<version>.war: Tomcat unpacks that to a directory with '#' in its
# name, and libraries that turn file paths into URLs read '#' as a fragment and break.
#
# Requires: Linux, bash 4+, curl, unzip or jar. On the <Host>: autoDeploy="true" (the default) and
# undeployOldVersions="true" (not the default), or old versions are never undeployed.
# Exit status: 0 if every WAR deployed, 1 otherwise.
set -u
export LC_ALL=C   # byte-order sort, same as the String comparison Tomcat uses to order versions

die() { echo "!! $*" >&2; exit 1; }
ts() { date '+%F %T'; }

BASE=${CATALINA_BASE:-}; APPS=; URL=http://127.0.0.1:8080; HOST=localhost; KEEP=1; TIMEOUT=300; LOG=
declare -A SMOKE
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE=$2; shift 2 ;;
    --apps) APPS=$2; shift 2 ;;
    --url) URL=$2; shift 2 ;;
    --smoke) SMOKE[${2%%=*}]=${2#*=}; shift 2 ;;
    --keep) KEEP=$2; shift 2 ;;
    --timeout) TIMEOUT=$2; shift 2 ;;
    --host) HOST=$2; shift 2 ;;
    --log) LOG=$2; shift 2 ;;
    -h|--help) sed -n '2,/^set -u/{/^set -u/d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || die "no WAR given (see --help)"
[ -n "$BASE" ] || die "set --base or CATALINA_BASE"
BASE=$(readlink -f "$BASE"); APPS=$(readlink -m "${APPS:-$BASE/apps}")
DESC_DIR=$BASE/conf/Catalina/$HOST
D14='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'   # a version, exactly

# ---- preflight ----
command -v curl >/dev/null || die "curl not found"
case "$APPS/" in "$BASE/webapps/"*) die "--apps must be outside webapps/: Tomcat ignores a docBase inside the appBase" ;; esac
case "$APPS" in *[\&\<\"]*) die "--apps must not contain & < or \" (it is written into XML)" ;; esac
mkdir -p "$APPS" "$DESC_DIR" 2>/dev/null && [ -w "$DESC_DIR" ] && [ -w "$APPS" ] \
  || die "cannot write $DESC_DIR or $APPS as $(id -un); run as the user Tomcat runs as"
if [ -z "$LOG" ]; then
  LOG=$BASE/logs/catalina.out
  # ponytail: the dated log is picked once, so a deploy that crosses midnight times out; pass --log if that matters
  [ -f "$LOG" ] || LOG=$BASE/logs/catalina.$(date +%F).log
fi
[ -f "$LOG" ] || die "Tomcat log $LOG not found; pass --log"
grep -q 'autoDeploy="false"' "$BASE/conf/server.xml" && die "autoDeploy is off in server.xml; descriptors are never picked up"
grep -q 'undeployOldVersions="true"' "$BASE/conf/server.xml" \
  || echo "!! warning: undeployOldVersions is not \"true\" on the <Host>; old versions will stay deployed forever"

unpack() {
  if command -v unzip >/dev/null; then unzip -q "$1" -d "$2"
  else ( cd "$2" && "${JAVA_HOME:+$JAVA_HOME/bin/}jar" xf "$1" ); fi
}
new() { tail -n +"$((N + 1))" "$LOG"; }            # Tomcat log lines since the last start()
deployed() { grep -Fqs "\"$1\"" "$DESC_DIR/$NAME"##*.xml; }   # is a descriptor of $NAME pointing at this directory?

# start DIR VERSION: deploy DIR as VERSION of $NAME and wait for Tomcat; sets V DESC N STATE (up|failed|timeout)
start() {
  V=$2; DESC=$DESC_DIR/$NAME##$V.xml; N=$(wc -l < "$LOG")
  # Tomcat only scans *.xml: write a .tmp and rename so it never reads half a file
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<Context docBase="%s" />\n' "$1" > "$DESC.tmp" && mv "$DESC.tmp" "$DESC"
  STATE=timeout
  for ((i = 0; i < TIMEOUT; i += 2)); do
    new | grep -Fq "$NAME##$V.xml] has finished in" && { STATE=up; break; }
    sleep 2
  done
  # Tomcat logs "has finished" even when the context failed to start. A failed context is not mapped,
  # so a smoke request would be answered by the old version and pass. Check for the failure first.
  new | grep -F -e "[$CTX##$V] startup failed" -e "Error deploying deployment descriptor" | grep -Fq "##$V" && STATE=failed
  return 0
}

# With undeployOldVersions, Tomcat undeploys the previous version on its next background run (10s by
# default) after a newer one starts, unless the previous one still has sessions. A stateless API never
# has any, so by the time a smoke test fails the version to fall back to can be gone. Redeploy it.
restore_prev() {
  [ -n "$PREV" ] && [ -d "$PREV" ] || return 0
  deployed "$PREV" && return 0
  # the seed stands in for the copy in webapps/: while Tomcat still serves that one, there is nothing to restore
  [ "$PREV" = "$SEED" ] && { [ -e "$BASE/webapps/$NAME.war" ] || [ -d "$BASE/webapps/$NAME" ]; } && return 0
  sleep 1   # a version string strictly greater than the failed one
  start "$PREV" "$(date -u +%Y%m%d%H%M%S)"
  echo "!! Tomcat had already undeployed the previous version; redeployed $PREV as version $V (start=$STATE)"
}

FAIL=0
for w in "$@"; do
  WAR=$(readlink -f "$w")
  [ -f "$WAR" ] || { echo "!! $w not found"; FAIL=1; continue; }
  NAME=$(basename "$WAR" .war)                    # Tomcat context base name: ROOT, app, or a#b for /a/b
  SAFE=${NAME//\#/_}                              # directory name without '#'
  CTX=/${NAME//\#//}; [ "$NAME" = ROOT ] && CTX=
  NEWV=$(date -u +%Y%m%d%H%M%S)                   # UTC and fixed width: later deploy = greater string, even across DST
  DOC=$APPS/$SAFE-$NEWV
  SPEC=${SMOKE[$NAME]:-}; SPATH=${SPEC%%,*}; SOK=
  case "$SPEC" in *,*) SOK=${SPEC#*,} ;; esac
  SPATH=${SPATH:-$CTX/}; SOK=${SOK:-'^([23][0-9][0-9]|401|403)$'}
  echo "---- $NAME -> version $NEWV ($(stat -c %s "$WAR") bytes)"

  NEWEST=$(ls "$DESC_DIR/$NAME"##*.xml 2>/dev/null | sort | tail -1)
  if [ -n "$NEWEST" ] && [[ "$NEWEST" > "$DESC_DIR/$NAME##$NEWV.xml" ]]; then
    echo "!! $NEWEST sorts after version $NEWV, so the new version would never get traffic; remove it first"
    FAIL=1; continue
  fi
  # what to fall back to: the directory the newest deployed version runs from
  PREV=; [ -n "$NEWEST" ] && PREV=$(sed -n 's/.*docBase="\([^"]*\)".*/\1/p' "$NEWEST")
  SEED=$APPS/$SAFE-00000000000000                 # sorts before every real version
  if [ -e "$BASE/webapps/$NAME.war" ] || [ -d "$BASE/webapps/$NAME" ]; then
    if [ -z "$NEWEST" ]; then
      # First versioned deploy of an app that lives in webapps/. Tomcat deletes that copy as soon as a
      # newer version is up and it has no sessions, so keep a copy to fall back to.
      if [ ! -d "$SEED" ]; then
        if [ -d "$BASE/webapps/$NAME" ]; then cp -a "$BASE/webapps/$NAME" "$SEED"
        else mkdir -p "$SEED" && unpack "$BASE/webapps/$NAME.war" "$SEED"
        fi || { echo "!! cannot copy webapps/$NAME to $SEED"; rm -rf "$SEED"; FAIL=1; continue; }
      fi
      PREV=$SEED
      echo "== first versioned deploy of $NAME: copied webapps/$NAME to $SEED; Tomcat deletes the webapps copy once it has no sessions"
    elif [ "$BASE/webapps/$NAME.war" -nt "$NEWEST" ]; then
      echo "!! warning: webapps/$NAME.war is newer than the current descriptor; as the unversioned (lowest) version it gets no new sessions"
    fi
  fi

  rm -rf "$DOC"; mkdir -p "$DOC"
  unpack "$WAR" "$DOC" || { echo "!! cannot unpack $WAR"; rm -rf "$DOC"; FAIL=1; continue; }

  echo "== $(ts) writing descriptor, waiting for Tomcat (up to ${TIMEOUT}s)"
  start "$DOC" "$NEWV"
  if [ $STATE = timeout ]; then
    if ! new | grep -Fq "$NAME##$V.xml]"; then
      echo "!! Tomcat never mentioned the descriptor in $LOG: is it running, and is this its log (--log)?"
    elif new | grep -Fq "Deploying deployment descriptor"; then
      echo "!! still starting after ${TIMEOUT}s; raise --timeout"
    else
      # ponytail: English log messages only. Matching translated ones would miss a failed start and
      # report success, so a non-English Tomcat is rejected instead; add locales here if someone needs them.
      echo "!! Tomcat logged the descriptor, but not in English: start Tomcat with -Duser.language=en"
    fi
  fi

  CODE=000
  if [ $STATE = up ]; then
    for i in 1 2 3; do   # the first hit may compile JSPs
      CODE=$(curl -s -o /dev/null -m 60 -w '%{http_code}' "$URL$SPATH")
      [[ $CODE =~ $SOK ]] && break
      sleep 5
    done
  fi

  if [ $STATE = up ] && [[ $CODE =~ $SOK ]]; then
    echo "== $(ts) smoke HTTP $CODE ok: $URL$SPATH"
    ln -sfn "$DOC" "$APPS/$SAFE-current"
    # prune directories no descriptor points at any more, keeping the newest KEEP for rollback
    keep=$KEEP
    for d in $(ls -d "$APPS/$SAFE"-$D14 2>/dev/null | sort -r); do
      [ "$d" = "$DOC" ] && continue
      deployed "$d" && continue
      if [ "$keep" -gt 0 ]; then keep=$((keep - 1)); continue; fi
      rm -rf "$d" && echo "   pruned $d"
    done
  else
    echo "!! $(ts) $NAME failed (start=$STATE, smoke HTTP $CODE): removing the descriptor"
    BADDESC=$DESC; BADV=$V; BADN=$N
    restore_prev                 # first, so the failing version keeps answering while the previous one starts
    rm -f "$BADDESC"
    N=$BADN
    if new | grep -Fq "$NAME##$BADV.xml]"; then   # Tomcat had picked it up: let it undeploy before moving the files
      for ((i = 0; i < 60; i += 2)); do new | grep -Fq "Undeploying context [$CTX##$BADV]" && break; sleep 2; done
    fi
    mv "$DOC" "$DOC.failed" 2>/dev/null
    echo "   kept $DOC.failed for inspection; Tomcat said:"
    new | grep -E "SEVERE|Caused by" | tail -8 | cut -c1-200
    restore_prev                 # again: Tomcat may have undeployed it between the first check and the removal
    FAIL=1
  fi
done
exit $FAIL
