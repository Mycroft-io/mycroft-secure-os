<p align="center">
  <img src="docs/branding/mycroft-secure-os-banner.svg" alt="Mycroft Secure OS: an immutable Fedora server for remote multi-user KDE Plasma desktops" width="100%">
</p>

# Mycroft Secure OS

An immutable, bootc-based Fedora Kinoite 45 terminal server image that gives each user their own headless
KDE Plasma desktop in the browser. It runs [Mycroft securesessiond](https://github.com/mycroft-io/securesessiond) for per-user RDP sessions and Apache Guacamole in front of it, served over HTTPS by Caddy.

![Screenshot of a Guac session](docs/screenshot.png)

## How it works

A client browser connects to Caddy on 443, which proxies to Guacamole. guacd then opens RDP to
securesessiond on loopback. Guacamole only accepts encrypted JSON logins
([guacamole-auth-json](https://guacamole.apache.org/doc/gug/json-auth.html)) from your server, so it
has no user database or login form. Sessions use single-use tokens, so each connection needs a fresh
link.

Guacamole is built from upstream commits pinned in the Dockerfile (`GUACD_REV` and
`GUAC_CLIENT_REV`). To try others without changing the pin, run
`make image GUACD_REV=<commit> GUAC_CLIENT_REV=<commit>`.

## Provisioning

Mycroft Server OS uses cloud-init to provision the server configuration:

```yaml
write_files:
  - path: /etc/securesessiond/key
    permissions: "0600"
    content: <at least 32 random bytes, shared with your backend>
  - path: /etc/mycroft/address   # optional: IP or hostname for a Let's Encrypt certificate
    content: <your server address>
runcmd:
  - systemctl enable --now sshd
  - systemctl restart securesessiond tomcat || true
```

If no address is set, Caddy serves `localhost` with its own CA. Users are created the first time a
valid token arrives for them.

## Building

`make` builds a bootable disk image and a `seed.iso` that cloud-init reads its config from. 

The config comes from `seed/user-data` and `seed/meta-data`, plus a random token key that is also saved
to `output/seed/key`.The seed's `mycroft` user has the password `mycroft`, so it's for testing only.

```sh
make # output/qcow2/disk.qcow2 and seed.iso (needs root)
```

## Development

```sh
dev/vm.sh up        # boot a throwaway VM (users mycroft/alice/bob)
dev/vm.sh url alice # one-time browser link (https://localhost:18443)
dev/vm.sh upgrade   # rebuild the image and bootc upgrade the VM
dev/vm.sh ssh
dev/vm.sh destroy
```

Only the first disk build needs root. `VIRGL=1 dev/vm.sh up` gives the VM GPU acceleration.

## Updating

Edit the `Dockerfile`, push the image to a registry, and run `bootc upgrade` on the machines.

## License

Mycroft Secure OS is licensed under the [GNU Affero General Public License v3.0](LICENSE) (`AGPL-3.0-or-later`).
