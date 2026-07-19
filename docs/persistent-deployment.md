# Persistent Pluto deployment

The NOAA Scanner follows the Pluto storage lifecycle instead of installing
into the read-only firmware image.

| Location | Lifecycle | Contents |
| --- | --- | --- |
| `/mnt/jffs2/pluto-noaa-scanner` | Persistent flash | Web app, lighttpd config, startup script |
| `/tmp/pluto-noaa-scanner` | Recreated at boot | PID, logs, upload scratch space |
| `/media/pluto-noaa-scanner/install/current` | Optional SD card | Read-only recovery installer bundle |

`deploy/deploy.sh` stages files temporarily, installs the canonical copy in
JFFS2, and adds only the following managed block to `/mnt/jffs2/autorun.sh`:

```sh
# BEGIN pluto-noaa-scanner (managed)
if [ -x /mnt/jffs2/pluto-noaa-scanner/bin/S81lighttpd-noaa ]; then
  /mnt/jffs2/pluto-noaa-scanner/bin/S81lighttpd-noaa start
fi
# END pluto-noaa-scanner (managed)
```

Other autorun commands are preserved. Reinstalling replaces the marked block,
so it cannot accumulate duplicate startup commands.

## Install and verify

```sh
./deploy/deploy.sh --check-only
./deploy/deploy.sh
```

After a reboot, verify the persistent service and the volatile runtime:

```sh
ssh root@192.168.2.1 '/mnt/jffs2/pluto-noaa-scanner/bin/S81lighttpd-noaa status'
curl http://192.168.2.1:8060/system/health
```

## Recover from the SD bundle

The application does not need the SD card to run. If the JFFS2 copy is removed
or damaged, reinstall it from the optional recovery bundle:

```sh
ssh root@192.168.2.1 \
  'sh /media/pluto-noaa-scanner/install/current/install-pluto-noaa.sh \
  /media/pluto-noaa-scanner/install/current'
```

Run `deploy/undeploy.sh` to stop the service, remove its managed autorun block,
and remove only the three app-owned storage trees.
