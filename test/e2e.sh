#!/usr/bin/env bash
# End-to-end check against a real Tomcat. Runs inside an official image:
#   docker run --rm -v "$PWD":/w:ro tomcat:11.0 bash /w/test/e2e.sh
set -u
cd "$CATALINA_HOME" || exit 2
U=http://127.0.0.1:8080
DEPLOY="bash /w/tomcat-zero-downtime-deploy.sh --base $CATALINA_HOME --timeout 60"
DESC=conf/Catalina/localhost
P=0; F=0
ok() { if eval "$2"; then echo "ok   $1"; P=$((P + 1)); else echo "FAIL $1   [$2]"; F=$((F + 1)); fi; }
get() { curl -s "$@" | tr -d '[:space:]'; }

# war DIR NAME BODY [bad|http500]: JSP only, so the same WAR runs on javax (9.0) and jakarta (10.1+) Tomcats
war() {
  local d=/tmp/src/$1; rm -rf "$d"; mkdir -p "$d/WEB-INF" "/tmp/wars/$1"
  echo "<%@ page session=\"false\" %>$3" > "$d/index.jsp"
  echo "$3" > "$d/s.jsp"                                   # creates a session
  echo '<% session.invalidate(); %>bye' > "$d/bye.jsp"
  [ "${4:-}" = http500 ] && echo '<%@ page session="false" %><% response.sendError(500); %>' > "$d/index.jsp"
  [ "${4:-}" = bad ] && echo '<web-app xmlns="http://xmlns.jcp.org/xml/ns/javaee" version="3.1"><listener><listener-class>no.such.Listener</listener-class></listener></web-app>' > "$d/WEB-INF/web.xml"
  ( cd "$d" && jar cf "/tmp/wars/$1/$2.war" . )
}

# the official image ships without curl
command -v curl > /dev/null || { apt-get update -qq && apt-get install -y -qq curl > /dev/null; } || { echo "cannot install curl"; exit 2; }
sed -i 's/autoDeploy="true"/autoDeploy="true" undeployOldVersions="true"/' conf/server.xml
# background run every 2s instead of 10s: faster, and Tomcat undeploys a session-less previous version
# well before a failing smoke test gives up, which is the case the restore logic exists for
sed -i 's/<Engine name="Catalina"/<Engine name="Catalina" backgroundProcessorDelay="2"/' conf/server.xml
bin/catalina.sh start > /dev/null
for i in $(seq 1 60); do curl -s -o /dev/null $U/ && break; sleep 1; done
curl -s -o /dev/null $U/ || { echo "Tomcat did not come up"; exit 2; }
bin/version.sh | grep -E 'Server number|JVM Version'

war v1 app v1; war v2 app v2; war v3 app v3; war bad app bad bad; war e500 app e500 http500
war root ROOT root; war ml 'a#b' ml

$DEPLOY /tmp/wars/v1/app.war;  ok "v1 deploys" "[ $? = 0 ] && [ \"\$(get $U/app/)\" = v1 ]"
D1=$(ls $DESC/app##*.xml); V1DIR=$(readlink apps/app-current)
get -c /tmp/jar $U/app/s.jsp > /dev/null                   # a session that lives on v1
sleep 1

$DEPLOY /tmp/wars/v2/app.war;  ok "v2 deploys" "[ $? = 0 ]"
ok "request without a session gets v2"   "[ \"\$(get $U/app/)\" = v2 ]"
ok "request with the v1 session stays on v1" "[ \"\$(get -b /tmp/jar $U/app/)\" = v1 ]"
V2DIR=$(readlink apps/app-current)
sleep 1

$DEPLOY /tmp/wars/bad/app.war; ok "WAR that fails to start is rejected" "[ $? != 0 ]"
ok "traffic still on v2 after failed start" "[ \"\$(get $U/app/)\" = v2 ]"
ok "failed descriptor removed"              "[ \"\$(ls $DESC/app##*.xml | wc -l)\" = 2 ]"
ok "failed directory kept as .failed"       "ls -d apps/app-*.failed > /dev/null"
ok "current still points at v2"             "[ \"\$(readlink apps/app-current)\" = $V2DIR ]"
sleep 1

OUT=$($DEPLOY --smoke 'app=/app/,^200$' /tmp/wars/e500/app.war); RC=$?; echo "$OUT"
ok "WAR that fails the smoke test is rejected" "[ $RC != 0 ]"
ok "previous version, undeployed by Tomcat meanwhile, is redeployed" "echo \"\$OUT\" | grep -q 'redeployed $V2DIR'"
ok "traffic back on v2 after failed smoke"  "[ \"\$(get $U/app/)\" = v2 ]"

get -b /tmp/jar $U/app/bye.jsp > /dev/null                 # end the v1 session
for i in $(seq 1 30); do [ -f "$D1" ] || break; sleep 2; done
ok "Tomcat undeploys v1 once its session ends" "[ ! -f '$D1' ]"
ok "Tomcat leaves the external directory behind" "[ -d $V1DIR ]"

$DEPLOY --keep 0 /tmp/wars/v3/app.war; ok "v3 deploys" "[ $? = 0 ] && [ \"\$(get $U/app/)\" = v3 ]"
ok "prune removes the undeployed v1 directory" "[ ! -d $V1DIR ]"

$DEPLOY /tmp/wars/root/ROOT.war;  ok "ROOT.war deploys at /"      "[ $? = 0 ] && [ \"\$(get $U/)\" = root ]"
$DEPLOY '/tmp/wars/ml/a#b.war';   ok "a#b.war deploys at /a/b"    "[ $? = 0 ] && [ \"\$(get $U/a/b/)\" = ml ]"
ok "no directory name contains #" "! ls apps | grep -q '#'"

# the first versioned deploy of an app that still lives in webapps/: Tomcat deletes that copy once a
# newer version is up and it has no sessions, so a failed deploy must be able to bring it back
war old legacy old; war l500 legacy l500 http500; war lnew legacy lnew
cp /tmp/wars/old/legacy.war webapps/legacy.war
for i in $(seq 1 30); do [ "$(get $U/legacy/)" = old ] && break; sleep 1; done
$DEPLOY --smoke 'legacy=/legacy/,^200$' /tmp/wars/l500/legacy.war; ok "first versioned deploy that fails its smoke test is rejected" "[ $? != 0 ]"
ok "the app that lived in webapps/ is served again" "[ \"\$(get $U/legacy/)\" = old ]"
sleep 1
$DEPLOY --smoke 'legacy=/legacy/,^200$' /tmp/wars/l500/legacy.war; ok "a second failure is rejected too" "[ $? != 0 ]"
ok "and the app is still served" "[ \"\$(get $U/legacy/)\" = old ]"
sleep 1
$DEPLOY /tmp/wars/lnew/legacy.war; ok "then a good versioned deploy takes over" "[ $? = 0 ] && [ \"\$(get $U/legacy/)\" = lnew ]"

echo "passed $P, failed $F"
[ $F = 0 ]
