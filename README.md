# tomcat-zero-downtime-deploy

[![test](https://github.com/alankaz19/tomcat-zero-downtime-deploy/actions/workflows/test.yml/badge.svg)](https://github.com/alankaz19/tomcat-zero-downtime-deploy/actions/workflows/test.yml)

Zero-downtime WAR deploys for Apache Tomcat, as one bash script and a GitHub Action. It uses Tomcat's own
[parallel deployment](https://tomcat.apache.org/tomcat-11.0-doc/config/context.html#Parallel_deployment):
the new version starts next to the old one, new visitors go to the new version, and visitors with a
session stay on the old version until their session ends.

What the script adds on top of Tomcat:

- **A smoke test with automatic rollback.** If the new version fails to start, or its smoke request
  fails, the script removes it and the old version keeps serving.
- **No `#` in directory names.** `app##2.war` unpacks to a directory called `app##2`. Libraries that
  turn file paths into URLs read `#` as a fragment and break. The script unpacks to `apps/app-<version>/`
  and points a context descriptor at it instead.
- **Clean-up.** Old version directories are pruned once Tomcat has undeployed them.

## Requirements

- Linux, bash 4+, `curl`, and `unzip` or the JDK's `jar`.
- Tomcat 9.0, 10.1 or 11.0, logging in English (`-Duser.language=en` if the machine's locale is not).
- On the `<Host>` in `server.xml`: `autoDeploy="true"` (the default) and `undeployOldVersions="true"`
  (not the default). Without the second, old versions stay deployed forever.
- Run it on the Tomcat host as the user Tomcat runs as.

## Usage

```sh
tomcat-zero-downtime-deploy.sh --base /opt/tomcat app.war api.war
tomcat-zero-downtime-deploy.sh --base /opt/tomcat --smoke 'api=/api/health,^200$' api.war
```

The WAR's file name is the context, as in Tomcat: `app.war` serves `/app`, `ROOT.war` serves `/`,
`a#b.war` serves `/a/b`.

| Option | Default | |
|---|---|---|
| `--base DIR` | `$CATALINA_BASE` | Tomcat's base directory |
| `--apps DIR` | `BASE/apps` | where unpacked versions live; must be outside `webapps/` |
| `--url URL` | `http://127.0.0.1:8080` | base URL for smoke requests |
| `--smoke NAME=PATH[,REGEX]` | context path, `^([23][0-9][0-9]\|401\|403)$` | smoke path and accepted status for `NAME.war` |
| `--keep N` | `1` | undeployed old versions to keep on disk per app |
| `--timeout SEC` | `300` | how long to wait for a version to start |
| `--host NAME` | `localhost` | Tomcat Host name |
| `--log FILE` | `logs/catalina.out`, else today's `catalina.<date>.log` | Tomcat log to watch |

Exit status is 0 if every WAR deployed and 1 otherwise. `apps/<name>-current` is a symlink to the
version that last passed its smoke test.

## GitHub Action

The Action copies the WARs to the Tomcat host over SSH and runs the script there. Nothing has to be
installed on the host beforehand.

```yaml
- uses: alankaz19/tomcat-zero-downtime-deploy@v1
  with:
    wars: build/app.war build/api.war
    host: tomcat.example.com
    user: deploy
    sudo-user: tomcat            # only if Tomcat does not run as the SSH user
    ssh-key: ${{ secrets.DEPLOY_SSH_KEY }}
    known-hosts: ${{ vars.DEPLOY_KNOWN_HOSTS }}   # output of: ssh-keyscan tomcat.example.com
    base: /opt/tomcat
    smoke: |
      api=/api/health,^200$
```

`known-hosts` is required: the host key is pinned, there is no trust-on-first-use. With `sudo-user`,
the SSH user needs passwordless sudo to that user for `bash`. The other inputs (`port`, `apps`, `url`,
`keep`, `timeout`, `tomcat-host`, `log`) mirror the script's options.

On a self-hosted runner that already runs on the Tomcat host, call the script directly instead.

## What to know before relying on it

- **A version that starts but fails its smoke test serves traffic for a moment.** Tomcat sends
  session-less requests to the newest version as soon as it starts. The smoke test runs right after.
- **Tomcat may undeploy the old version before the smoke test finishes.** With `undeployOldVersions`,
  Tomcat removes the previous version on its next background run (10 seconds by default) if it has no
  sessions. A stateless API never has any. When the script rolls back and finds the previous version
  gone, it redeploys that version's directory under a new version number.
- **The first versioned deploy of an app that lives in `webapps/` moves it out of there.** Tomcat
  deletes `webapps/<name>.war` and its directory once that copy has no sessions. The script copies
  the app to `apps/<name>-00000000000000` first and redeploys that copy if the new version fails.
  Apps deployed through an unversioned descriptor in `conf/` are not covered.
- **English log messages only.** The script reads Tomcat's log to learn that a version started or
  failed. On a non-English Tomcat it rejects the deploy and says so.

## Tests

`test/e2e.sh` runs 24 checks against a real Tomcat: deploy, session pinning, a WAR that fails to
start, a WAR that fails its smoke test, restore of an undeployed previous version, pruning, `ROOT.war`,
a multi-level context, and the first versioned deploy of an app that lives in `webapps/`.

```sh
docker run --rm -v "$PWD":/w:ro tomcat:11.0 bash /w/test/e2e.sh
```

CI runs it on Tomcat 9.0, 10.1 and 11.0, plus a deploy through the Action over SSH. 8.5.100 passed
the same checks when last tried by hand, but 8.5 is end-of-life and not a supported target.

## License

MIT. Apache Tomcat is a trademark of the Apache Software Foundation; this project is not affiliated
with or endorsed by it.
