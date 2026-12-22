# Android Cloud: architecture and plan

One person, one persistent real Android device, used from iPhone Safari.
No billing, sign-up, multi-user support, scaling or Google Play.

## Technology choice

The target is an ordinary x86 VPS without nested virtualization, so there is no `/dev/kvm`.

| Option | Needs | Verdict |
|---|---|---|
| **Redroid** | `binder` kernel driver, Docker | **Selected.** Runs Android in a container without KVM; persistent `/data`; ARM translation included in published images |
| Android Emulator | KVM for usable speed | Rejected: no KVM |
| Cuttlefish | KVM | Rejected: no KVM. Best alternative on bare metal |
| Android-x86 | A virtual machine | Rejected: same KVM problem, and development has slowed |
| Waydroid | `binder`, a Wayland session | Rejected: built for desktops, harder to run headless |
| Anbox Cloud | Canonical's commercial platform | Rejected: too much for one user |

Checked on 2026-12-22: Ubuntu 26.04's `linux-modules-7.0.0-56-generic` package contains
`binder_linux` with binderfs. There is no `linux-modules-extra` package on 26.04, and no
`ashmem`, so Redroid runs with `androidboot.use_memfd=true`.

**Not yet proven:** that Android boots on the target server. `infra/poc.sh` tests this.

## Architecture

```
iPhone Safari --HTTPS/WSS--> reverse proxy --> Next.js app (login, dashboard)
                                          \-> device service (Node.js)
                                                | ADB, 127.0.0.1 only
                                                v
                                              Redroid container --> /data volume
```

- **Screen:** scrcpy server in Android encodes H.264; the device service relays it over
  WebSocket; Safari decodes it with WebCodecs.
- **Input:** touch events go back on the same socket as scrcpy control messages.
- **Data:** SQLite for the login, sessions and APK records.
- **Security:** one account, hashed password, HTTP-only session cookie, login rate limit,
  origin check on WebSockets, APK size limit, ClamAV scan, uploads deleted after install.

## Known limits

- Redroid runs privileged. A malicious APK could compromise the whole server.
- No GPU: 3D apps will be slow.
- Apps requiring Play Integrity or Google Play services may not run.
- Location is delivered through a test provider, so apps can see it is a mock location.
  That flag is not hidden.
- Location and camera work only while the page is open in Safari.
- Camera has no ready-made Redroid solution and may need a custom image.

## Layout

```
android-cloud/
  docs/     this plan
  infra/    server scripts, compose file, proxy configuration
  web/      Next.js app             (step 2)
  device/   Node.js device service  (step 2)
```

## Steps

Each step ends with a test on the real server.

1. **Prove it.** Boot Android; install and open the target app; test sign-in, location and
   camera. Gate: stop and review if the app cannot work.
2. **Stream it.** Device service, live screen, touch, typing and navigation in iPhone
   Safari, behind HTTPS and login.
3. **Install apps.** Upload, validate, scan, install, launch, uninstall, with real errors.
4. **iPhone sensors.** Forward location, then camera if step 1 shows a way.
5. **Finish the MVP.** Start, stop and restart; rotation; screenshots; reconnection; backup.

## Step 1 commands

```bash
sudo bash poc.sh check              # changes nothing
sudo bash poc.sh boot               # installs Docker if missing, boots Android
sudo bash poc.sh install app.apk
sudo bash poc.sh stop
```

| Variable | Default | Purpose |
|---|---|---|
| `IMAGE` | `redroid/redroid:13.0.0-latest` | Android version |
| `ADB_PORT` | `5555` | Local-only ADB port |
| `MEMORY_GB` | `5` | Memory limit |
| `CPUS` | `3` | CPU limit |
| `BOOT_TIMEOUT` | `240` | Seconds to wait for boot |
| `OUT_DIR` | `/root/android-cloud-poc` | Screenshots |
