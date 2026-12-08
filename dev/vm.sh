#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mycroft Technologies Inc.
#
# rootless dev loop. the vm tracks localhost/mycroft-secure-os:dev through a registry on
# 127.0.0.1:5000 (10.0.2.2:5000 from inside), the same way servers do bootc upgrade.
#
#   dev/vm.sh up            boot it in a qemu window (first run creates it on top of
#                           output/qcow2/disk.qcow2)
#   dev/vm.sh push          make image, push it to the dev registry
#   dev/vm.sh upgrade       push, then bootc switch/upgrade the vm and reboot into it
#   dev/vm.sh ssh [cmd]     ssh in as mycroft (passwordless sudo)
#   dev/vm.sh url [user]    print a one-time guacamole url for user's desktop (default mycroft)
#   dev/vm.sh down          power off
#   dev/vm.sh destroy       down and throw the disk away
#
# the qemu window is the vm: closing it kills the vm. the serial console goes to
# dev/state/serial.log.
#
# ports on the host: ssh 2222, rdp (securesessiond) 13389, https (caddy) 18443, guacamole directly 18080
set -euo pipefail

cd "$(dirname "$0")/.."
d=dev/state
base=output/qcow2/disk.qcow2
ref=10.0.2.2:5000/mycroft-secure-os:dev
ssh_opts=(-p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

running() { [ -f $d/vm.pid ] && kill -0 "$(cat $d/vm.pid)" 2>/dev/null; }
vssh() { ssh "${ssh_opts[@]}" mycroft@127.0.0.1 "$@"; }

wait_ssh() {
    for _ in $(seq 120); do
        vssh true 2>/dev/null && return
        sleep 2
    done
    echo "vm never came up on ssh, see $d/serial.log" >&2
    exit 1
}

seed() {
    local key
    key=$(cat ~/.ssh/id_ed25519.pub)
    mkdir -p $d/seed
    # dev only: fixed signing key and two test users with no passwords, like sso users
    cat > $d/seed/user-data <<EOF
#cloud-config
users:
  - name: mycroft
    plain_text_passwd: mycroft
    lock_passwd: false
    groups: wheel
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: [$key]
  - name: alice
  - name: bob
write_files:
  - path: /etc/containers/registries.conf.d/50-mycroft-dev.conf
    content: |
      [[registry]]
      location = "10.0.2.2:5000"
      insecure = true
  - path: /etc/securesessiond/key
    permissions: "0600"
    content: mycroft-dev-key-not-secret-0123456789abcdef
growpart:
  mode: auto
  devices: [/sysroot]
runcmd:
  - systemctl enable --now sshd
  - systemctl restart securesessiond tomcat || true
EOF
    printf 'instance-id: mycroft-dev-%s\n' "$(date +%s)" > $d/seed/meta-data
    mkisofs -quiet -output $d/seed.iso -volid cidata -joliet -rock $d/seed/user-data $d/seed/meta-data
}

up() {
    running && return
    mkdir -p $d
    # no window without a desktop to put it on (ssh, ci)
    local display=gtk gpu=()
    [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || display=none
    # VIRGL=1: virtio-gpu with virgl, rendered on the host's gpu. needs a gl display; egl-headless
    # is one without a window
    if [ -n "${VIRGL:-}" ]; then
        gpu=(-device virtio-vga-gl)
        if [ $display = gtk ]; then display=gtk,gl=on; else display=egl-headless; fi
    fi
    if [ ! -f $d/vm.qcow2 ]; then
        qemu-img create -q -f qcow2 -b "$(realpath $base)" -F qcow2 $d/vm.qcow2 40G
        seed
    fi
    setsid qemu-system-x86_64 -M q35,accel=kvm -cpu host -smp 4 -m 8G \
        -bios /usr/share/edk2/ovmf/OVMF_CODE.fd \
        -drive file=$d/vm.qcow2,if=virtio \
        -drive file=$d/seed.iso,if=virtio,format=raw,readonly=on \
        -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:127.0.0.1:13389-:3389,hostfwd=tcp:127.0.0.1:18080-:8080,hostfwd=tcp:127.0.0.1:18443-:443 \
        "${gpu[@]}" -name mycroft-os-dev -display "$display" -serial file:$d/serial.log -pidfile $d/vm.pid \
        < /dev/null > $d/qemu.log 2>&1 &
    sleep 1
    running || { echo "qemu didn't start:" >&2; cat $d/qemu.log >&2; exit 1; }
    wait_ssh
}

push() {
    make image
    if ! podman container exists mycroft-registry; then
        podman run -d --name mycroft-registry -p 127.0.0.1:5000:5000 docker.io/library/registry:2 >/dev/null
    fi
    podman start mycroft-registry >/dev/null
    podman push -q --tls-verify=false localhost/mycroft-secure-os:dev 127.0.0.1:5000/mycroft-secure-os:dev
}

upgrade() {
    push
    up
    if vssh sudo bootc status --format=json | grep -q "\"$ref\""; then
        vssh sudo bootc upgrade
    else
        vssh sudo bootc switch "$ref"
    fi
    vssh sudo systemctl reboot || true
    sleep 5
    wait_ssh
    vssh sudo bootc status --booted | head -5
}

# stands in for the backend: mint a session token and wrap it in guacamole's encrypted json
# (hmac-sha256 signature + json, aes-128-cbc with a zero iv, base64). both expire in 2 minutes.
url() {
    local user=${1:-mycroft} key tok json data
    key=$(vssh sudo securesessiond subkey guacamole-json)
    tok=$(vssh sudo securesessiond mint "$user" --ttl 120)
    json=$(printf '{"username":"%s","expires":%s000,"connections":{"desktop":{"protocol":"rdp","parameters":{"hostname":"127.0.0.1","port":"3389","username":"%s","password":"%s","load-balance-info":"%s","security":"tls","ignore-cert":"true","resize-method":"display-update"}}}}' \
        "$user" "$(($(date +%s) + 120))" "$user" "$tok" "$tok")
    data=$({ printf '%s' "$json" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$key" -binary; printf '%s' "$json"; } |
        openssl enc -aes-128-cbc -K "$key" -iv 00000000000000000000000000000000 -nosalt -a -A |
        sed 's/+/%2B/g; s|/|%2F|g; s/=/%3D/g')
    echo "https://localhost:18443/connect/#$data"
}

down() {
    running || return 0
    vssh sudo systemctl poweroff 2>/dev/null || true
    for _ in $(seq 30); do running || return 0; sleep 1; done
    kill "$(cat $d/vm.pid)"
}

case "${1:-}" in
    up) up ;;
    push) push ;;
    upgrade) upgrade ;;
    ssh) shift; vssh "$@" ;;
    url) url "${2:-}" ;;
    down) down ;;
    destroy) down; rm -rf $d ;;
    *) sed -n '2,17p' "$0"; exit 1 ;;
esac
