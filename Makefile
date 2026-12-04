# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mycroft Technologies Inc.

IMAGE = localhost/mycroft-os
# guacamole is built from the tip of upstream main. resolving it to commits here means podman's
# cache is reused until main moves. pin with: make image GUACD_REV=<commit> GUAC_CLIENT_REV=<commit>
guac_main = $(or $(shell git ls-remote https://github.com/apache/guacamole-$(1).git refs/heads/main | cut -f1),main)
GUACD_REV ?= $(call guac_main,server)
GUAC_CLIENT_REV ?= $(call guac_main,client)
BUILD = podman build --build-context securesessiond=../securesessiond \
	--build-arg GUACD_REV=$(GUACD_REV) --build-arg GUAC_CLIENT_REV=$(GUAC_CLIENT_REV)

# bootc-image-builder writes $(IMAGE) into the disk as the ref `bootc upgrade` follows. for a disk
# that should upgrade from a registry, build with IMAGE=<registry>/mycroft-os:<tag>
BIB = sudo podman run --rm --privileged --security-opt label=type:unconfined_t \
	-v ./output:/output -v /var/lib/containers/storage:/var/lib/containers/storage \
	quay.io/centos-bootc/bootc-image-builder:latest --rootfs btrfs

.PHONY: build qcow2 gce image clean

# root build, in the storage bootc-image-builder reads
build:
	sudo $(BUILD) -t $(IMAGE) .

qcow2: build seed.iso
	mkdir -p output
	$(BIB) --type qcow2 $(IMAGE)

# output/gce/image.tar.gz, ready for `gcloud compute images create --source-uri`
gce: build
	mkdir -p output
	$(BIB) --type gce $(IMAGE)

# rootless build, used by dev/vm.sh
image:
	$(BUILD) -t $(IMAGE):dev .

# NoCloud datasource for cloud-init; the volume id must be `cidata`. seed/user-data plus a fresh
# random token key, which is also kept in output/seed/key for minting tokens.
seed.iso: seed/user-data seed/meta-data
	mkdir -p output/seed
	head -c 32 /dev/urandom | base64 > output/seed/key
	{ cat seed/user-data; printf 'write_files:\n  - path: /etc/securesessiond/key\n    permissions: "0600"\n    content: %s\n' "$$(cat output/seed/key)"; } > output/seed/user-data
	cp seed/meta-data output/seed/meta-data
	mkisofs -output $@ -volid cidata -joliet -rock output/seed/user-data output/seed/meta-data

clean:
	rm -rf output seed.iso
