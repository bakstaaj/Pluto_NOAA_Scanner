# How to build a safe SSH-based deploy script for an embedded Linux device

> The NOAA Scanner's current Pluto-specific storage and boot design is
> documented in [`persistent-deployment.md`](persistent-deployment.md). The
> examples below remain a general design guide; current code uses JFFS2 plus
> the firmware's persistent autorun hook instead of volatile rootfs paths.

This documents the pattern used in `deploy/deploy.sh`, `deploy/undeploy.sh`, and
`deploy/setup-pluto-auth.sh` in this project, generalized so it can be
reused for other embedded/SBC/router-style targets (anything reachable over
SSH/SCP with a BusyBox or minimal userland). It's written as a
step-by-step guide, not just a description of what exists here.

## The problem this pattern solves

Deploying a small web app or service to an embedded device is different
from deploying to a server you fully control:

- The device usually already runs firmware-owned services (a dashboard, an
  API, a management UI) that you must not break.
- The userland is often BusyBox-based - familiar tools (`scp`, `bash`,
  `netstat`) may be missing, old, or behave differently (see the SCP
  protocol note below).
- There's rarely a package manager or systemd - services are typically
  managed by numbered `/etc/init.d/SNN<name>` scripts and
  `start-stop-daemon`.
- You will run this script many times over a single debugging session, so
  it needs to be safe to re-run (idempotent), fail loudly and early on
  anything unexpected, and never silently touch something it doesn't own.
- You don't want to retype an SSH password every single time.

The design below addresses each of these directly.

## 1. Decide what you own vs. what you must never touch

Before writing anything, explicitly name:

- A dedicated persistent install location for your files (here:
  `/mnt/jffs2/pluto-noaa-scanner`, not the firmware's own `/www`).
- A dedicated port for your service (here: `8060`, never `80`).
- Dedicated config and startup paths below that app-owned tree, plus a
  dedicated volatile runtime tree under `/tmp/pluto-noaa-scanner`.

Write this decision down as a comment at the top of the deploy script
itself - every pre-flight check and cleanup step below exists to enforce
this boundary, so it's worth stating explicitly once, e.g.:

```bash
# This script and the config it installs never touch port 80, /www, or
# anything else the firmware's own dashboard/services depend on.
```

## 2. Handle the SSH/SCP quirks of the target's userland up front

Embedded SSH servers are frequently dropbear, not full OpenSSH, and often
only implement the legacy SCP protocol. If your client-side `scp` defaults
to the newer SFTP-based protocol, transfers will fail or hang against a
dropbear target. Two things to check when you start a new project:

```sh
ssh <user>@<host> "true"          # can you even connect?
scp -O somefile <user>@<host>:/tmp/    # does -O (legacy protocol) work?
```

If `-O` is required, bake it into every `scp` call in the script rather
than relying on the caller to remember it.

## 3. Write the password/auth layer first, as its own script

Don't bake password handling into the deploy script's core logic - it
creates repetition and makes it easy to accidentally leak a password into
logs or version control. Instead, write one small `ssh_cmd`/`scp_cmd`
wrapper pair used everywhere, and a separate one-time setup script.

**The wrapper pattern** (used in both `deploy.sh` and `undeploy.sh`):

```bash
ssh_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" ssh -o StrictHostKeyChecking=accept-new "$USER@$HOST" "$@"
  else
    ssh -o StrictHostKeyChecking=accept-new "$USER@$HOST" "$@"
  fi
}
scp_cmd() {
  if [ -n "${PLUTO_PASS:-}" ] && command -v sshpass >/dev/null 2>&1; then
    sshpass -p "$PLUTO_PASS" scp -O -o StrictHostKeyChecking=accept-new "$@"
  else
    scp -O -o StrictHostKeyChecking=accept-new "$@"
  fi
}
```

This degrades gracefully: no `PLUTO_PASS` set and no `sshpass` installed?
You just get the normal interactive password prompt, so the script still
works with zero setup.

**The one-time setup script** (`setup-pluto-auth.sh` here) offers the
person two paths, in order of preference:

1. **Install an SSH key** (recommended). Generate a keypair if one doesn't
   exist, append the public key to the device's `~/.ssh/authorized_keys`
   over one password-authenticated SSH call, then verify a key-only login
   works. After this, no password is ever needed again, and nothing
   secret is stored anywhere.

   ```bash
   ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519" -N ""
   PUBKEY=$(cat "$HOME/.ssh/id_ed25519.pub")
   ssh "$USER@$HOST" \
     "mkdir -p ~/.ssh && chmod 700 ~/.ssh && grep -qF \"$PUBKEY\" ~/.ssh/authorized_keys 2>/dev/null || echo \"$PUBKEY\" >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
   ```

   Some embedded dropbear builds keep `authorized_keys` at
   `/etc/dropbear/authorized_keys` instead of `~/.ssh/authorized_keys` -
   worth checking the target's dropbear docs/config if key install
   "succeeds" but key-only login still fails.

2. **Cache the password locally**, only if key auth isn't viable. Critical
   rules for doing this safely:
   - Write it to a file **outside the project repo entirely** (e.g.
     `$HOME/.config/<project>/deploy.env`), so it can never end up in git
     history even by accident.
   - Lock permissions to `600` (owner read/write only), and lock the
     containing directory to `700`.
   - Read the password with `read -rs` (hidden input, no echo), and
     `unset` the shell variable immediately after writing it to disk.
   - Never `echo`/print the password back out anywhere, including in
     error messages.

   ```bash
   mkdir -p "$CRED_DIR" && chmod 700 "$CRED_DIR"
   read -rsp "Password (hidden): " PW; echo
   ( umask 177; printf 'PLUTO_PASS=%q\n' "$PW" > "$CRED_FILE" )
   unset PW
   ```

Then in the main deploy script, auto-load that cached file if present and
no password was already exported:

```bash
CRED_FILE="$HOME/.config/<project>/deploy.env"
if [ -z "${PLUTO_PASS:-}" ] && [ -f "$CRED_FILE" ]; then
  source "$CRED_FILE"
fi
```

## 4. Structure the deploy script as a sequence of named, fail-fast stages

Each stage prints what it's doing, and `set -euo pipefail` at the top means
any unexpected failure stops the script immediately rather than cascading
into a half-deployed state. The stages, in order:

1. **Argument parsing** - support at least `--check-only` (run every
   pre-flight check, then stop, without changing anything) and `--no-start`
   (upload everything but don't restart the service). These make the
   script safe to run just to validate connectivity/config during
   debugging.

2. **Local file existence checks** - fail before you even connect if a
   required local file is missing:

   ```bash
   for f in "$WEB_DIR/index.html" "$DEPLOY_DIR/app.conf" "$DEPLOY_DIR/S81app"; do
     [ -f "$f" ] || { echo "Missing required file: $f" >&2; exit 1; }
   done
   ```

3. **Reachability check** - `ssh_cmd "true"` before anything else.

4. **Stop your own prior instance first** (idempotency). If your init
   script is already installed and running from a previous deploy, stop it
   via its own control script before checking for port conflicts -
   otherwise every re-run of the script will falsely detect "someone's
   using my port" (which is just your own last deploy):

   ```bash
   ssh_cmd "[ -x $REMOTE_INIT ] && $REMOTE_INIT stop 2>/dev/null; true"
   ```

5. **Port conflict check** - *after* stopping your own instance, confirm
   your target port is actually free, and treat anything still listening
   there as a genuine conflict worth stopping for:

   ```bash
   PORT_CHECK=$(ssh_cmd "netstat -tln 2>/dev/null || true")
   if echo "$PORT_CHECK" | grep -q ":$PORT "; then
     echo "WARNING: something else is using :$PORT" >&2
     exit 1
   fi
   ```

6. **Dependency check** - verify whatever runtime your service needs is
   actually present on the device (e.g. `lighttpd -v`), and fail with a
   clear message if not - it can't be installed by this script alone on a
   read-only or space-constrained firmware image, so say that.

7. **`--check-only` exit point** - if only pre-flight checks were
   requested, stop here, before making any changes.

8. **Upload files** - create the remote directory, `scp_cmd` the app files
   and the config/init script into place.

9. **Validate config before starting** - if your service supports a
   dry-run/syntax-check flag (e.g. `lighttpd -tt -f <conf>`), run it and
   fail before attempting to start a broken config:

   ```bash
   ssh_cmd "lighttpd -tt -f $REMOTE_CONF" || { echo "Config test failed" >&2; exit 1; }
   ```

10. **`--no-start` exit point** - if requested, stop here and print the
    manual start command.

11. **Start/restart the service** via its init script.

12. **Health checks** - actually curl/wget your own freshly-started
    service from the device itself, and check the *response content*, not
    just the exit code:

    ```bash
    ssh_cmd "wget -q -O - 'http://127.0.0.1:$PORT/index.html' | grep -qi '<title>'"
    ```

    If your app proxies to another local API, add a second health check
    that specifically exercises the proxy path - this catches an entire
    class of "service started fine but the reverse proxy config is wrong"
    bugs immediately, instead of leaving you to discover it later in a
    browser.

## 5. Write the init script to match the target's init system

For BusyBox-style `/etc/init.d` targets (no systemd), the whole script is
usually just a thin wrapper around `start-stop-daemon`:

```sh
#!/bin/sh
DAEMON=/usr/sbin/yourdaemon
CONF=/etc/yourapp.conf
PIDFILE=/var/run/yourapp.pid
NAME=yourapp

start() { start-stop-daemon -S -q -p "$PIDFILE" -x "$DAEMON" -- -f "$CONF"; }
stop()  { start-stop-daemon -K -q -p "$PIDFILE"; }

case "$1" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
```

The NOAA app keeps the familiar `S81...` name but starts it from one marked
block in `/mnt/jffs2/autorun.sh`; the firmware's `S98autostart` invokes that
persistent hook after mounting JFFS2.

## 6. Write the undeploy script as the exact mirror image

For every directory/file the deploy script creates, `undeploy.sh` should
remove it - nothing more:

```bash
ssh_cmd "[ -x $REMOTE_INIT ] && $REMOTE_INIT stop || true"
ssh_cmd "remove only the app's marked autorun block"
ssh_cmd "rm -rf /mnt/jffs2/yourapp /tmp/yourapp /media/yourapp"
```

Support a `--stop-only` flag for "stop it but leave the files in place for
now" during iterative debugging.

## 7. Checklist for adapting this to a new project

- [ ] Pick a docroot, port, config path, and init script name that cannot
      collide with anything the firmware/base image already owns.
- [ ] Confirm the target's SCP protocol needs (`-O` or not) and SSH server
      (dropbear vs OpenSSH - affects where `authorized_keys` lives).
- [ ] Write the `ssh_cmd`/`scp_cmd` wrappers first; every other stage uses
      them.
- [ ] Write `setup-pluto-auth.sh`-equivalent once per *target host type*,
      not per project - it's fully generic (just change the default host/
      user), so it can likely be copied verbatim.
- [ ] List local files required and fail fast if any are missing.
- [ ] Order pre-flight checks so your own prior deploy is stopped *before*
      the port-conflict check runs.
- [ ] Add a config validation step if your service supports one - do this
      before starting, not after.
- [ ] Add real health checks that inspect response content after starting,
      including one that specifically exercises any reverse-proxy path.
- [ ] Support `--check-only` and `--no-start`.
- [ ] Write the undeploy script as the mirror image, with `--stop-only`.
- [ ] Put actual values in env-var-overridable defaults
      (`HOST="${HOST:-...}"`) so the same script works against a second
      device just by exporting different values, no editing required.

## Files in this project implementing the pattern

- `deploy/deploy.sh` - the main deploy script (stages 1-12 above).
- `deploy/undeploy.sh` - the mirror-image removal script.
- `deploy/setup-pluto-auth.sh` - one-time SSH key/password setup, fully
  reusable as-is for any dropbear/OpenSSH target (just override
  `PLUTO_HOST`/`PLUTO_USER` or copy and rename the env vars).
- `deploy/S81lighttpd-noaa` - the BusyBox-style init script template.
- `deploy/lighttpd-noaa.conf` - the actual service config being deployed
  (project-specific; not part of the reusable pattern itself, but see its
  comments for a real example of working around a PCRE-less lighttpd
  build using array-prefix matching instead of regex conditionals - worth
  checking for on any embedded lighttpd target).
