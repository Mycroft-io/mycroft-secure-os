# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Mycroft Technologies Inc.
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as published
# by the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

FROM quay.io/fedora/fedora:45 AS build
RUN dnf -y install cargo gcc && dnf clean all
WORKDIR /src
# passed in with --build-context securesessiond=../securesessiond
COPY --from=securesessiond Cargo.toml Cargo.lock build.rs ./
COPY --from=securesessiond src src
RUN --mount=type=cache,target=/root/.cargo/registry --mount=type=cache,target=/src/target \
    cargo build --release --locked && cp target/release/securesessiond /securesessiond

# guacamole is built from upstream git, both halves pinned to commits on main (not a release, see
# below). bump GUACD_REV and GUAC_CLIENT_REV together; the Makefile and CI build these defaults.
#
# guacd: fedora's package is built against freerdp 2, which can't talk to krdp, and the 1.6.0
# release crashes with freerdp >= 3.31 (GUACAMOLE-2328, fixed on main).
FROM quay.io/fedora/fedora:45 AS guacd
ARG GUACD_REV=310c1fd49e6bf8ed20140918de8e25a572c5c8a1
RUN dnf -y install gcc make autoconf automake libtool perl-interpreter cairo-devel libjpeg-turbo-devel \
        libpng-devel libuuid-devel libwebp-devel openssl-devel freerdp-devel libwinpr-devel && dnf clean all
WORKDIR /src
RUN curl -fsSL https://github.com/apache/guacamole-server/archive/$GUACD_REV.tar.gz | tar -xz --strip-components=1
# freerdp's headers are full of deprecation warnings. guacd builds with -Werror, and with it
# on its configure checks fail too and quietly pick the freerdp 2 code paths.
RUN autoreconf -fi && \
    ./configure CFLAGS="-O2 -g -Wno-deprecated-declarations" --prefix=/usr --libdir=/usr/lib64 --sbindir=/usr/bin \
        --with-rdp --without-vnc --without-ssh --without-telnet --without-kubernetes \
        --disable-guacenc --disable-guaclog --disable-static > configure.log 2>&1 || { tail -30 configure.log; exit 1; }
RUN grep -q 'freerdp .* yes (3.x)' configure.log && grep -q 'structs have a context... yes' configure.log && \
    { make -j"$(nproc)" CFLAGS="-O2 -g -Wno-deprecated-declarations -Wno-error" > make.log 2>&1 && \
      make DESTDIR=/out install >> make.log 2>&1 || { grep -A8 -E ': error:' make.log | head -60; exit 1; }; } && \
    rm -rf /out/usr/include /out/usr/share && find /out -name '*.la' -delete

# the web app and the json auth extension, built the way upstream's own Dockerfile does
FROM docker.io/library/maven:3-eclipse-temurin-21 AS webapp
ARG GUAC_CLIENT_REV=b6f42bba46065b829a1a74101785018fe83e7ab1
RUN apt-get update -q && apt-get install -y -q --no-install-recommends gettext-base && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN curl -fsSL https://github.com/apache/guacamole-client/archive/$GUAC_CLIENT_REV.tar.gz | tar -xz --strip-components=1
RUN --mount=type=cache,target=/root/.m2 \
    mvn -B -q package -DskipTests -pl guacamole,extensions/guacamole-auth-json -am > /tmp/mvn.log 2>&1 || { tail -40 /tmp/mvn.log; exit 1; }
RUN mkdir /out && cp guacamole/target/guacamole-*.war /out/guacamole.war && \
    cp extensions/guacamole-auth-json/target/guacamole-auth-json-*.jar /out/guacamole-auth-json.jar

# upstream still builds for javax (tomcat 9). fedora has tomcat 10, so the war and the
# extension are converted to jakarta here.
FROM quay.io/fedora/fedora:45 AS guacamole
RUN dnf -y install tomcat-jakartaee-migration java-25-openjdk-headless unzip && dnf clean all
COPY --from=webapp /out/ /in/
RUN mkdir -p /out/home/extensions && \
    javax2jakarta /in/guacamole.war /tmp/guacamole.war && \
    javax2jakarta /in/guacamole-auth-json.jar /out/home/extensions/guacamole-auth-json.jar && \
    unzip -q /tmp/guacamole.war -d /out/webapp

FROM quay.io/fedora/fedora-kinoite:45

COPY resources/bg.png /usr/share/wallpapers/Mycroft/contents/images/1920x1080.png
COPY resources/metadata.json /usr/share/wallpapers/Mycroft/metadata.json
COPY rootfs/ /
COPY selinux/securesessiond.cil /usr/share/securesessiond/securesessiond.cil
COPY --from=build /securesessiond /usr/bin/securesessiond
# separate copy so it keeps bin_t, krdpserver runs it from inside the user's session
COPY --from=build /securesessiond /usr/libexec/securesessiond-auth
COPY --from=guacamole /out/ /usr/share/guacamole/
COPY --from=guacd /out/usr/ /usr/

# no display manager: desktops only exist as brokered sessions, the console is a text login.
#
# krdp checks nla logins against the login pam service (hardcoded), so the one-time
# session token has to be accepted there. anything else falls through to the normal stack.
#
# gwenview, okular and libreoffice ship as the fedora rpms.
# libreoffice-kf6 gives it plasma's file dialogs and look.
#
# openh264 from cisco's repo replaces fedora's noopenh264 stub, which can't encode: krdp needs it
# for h.264 video to rdp clients that ask for it (xfreerdp /gfx). guacamole doesn't use it.
#
# caddy terminates https in front of guacamole and securesessiond's /status, see
# rootfs/usr/libexec/mycroft-caddy-config. the image's firewalld zone only lets in ssh and
# ports above 1024, so http (acme and redirects) and https are opened here.
#
# mycroft-metadata-block keeps everyone but root away from the cloud metadata server, which
# serves the user-data with the main key in it. see rootfs/usr/share/mycroft/metadata-block.nft.
RUN sed -i '0,/^auth/s||auth       [success=done default=ignore] pam_exec.so quiet expose_authtok /usr/libexec/securesessiond-auth\n&|' /etc/pam.d/login && \
    grep -q securesessiond-auth /etc/pam.d/login && \
    semodule -i /usr/share/securesessiond/securesessiond.cil && \
    install -d /usr/lib/systemd/user/plasma-workspace.target.wants && \
    ln -s ../app-org.kde.krdpserver.service /usr/lib/systemd/user/plasma-workspace.target.wants/ && \
    dnf -y install cloud-init nftables tomcat caddy gwenview okular htop fastfetch \
        libreoffice-writer libreoffice-calc libreoffice-impress libreoffice-kf6 && \
    dnf -y remove --noautoremove plasma-welcome plasma-welcome-fedora && \
    dnf -y swap noopenh264 openh264 && dnf clean all && \
    ldconfig && ! ldd /usr/lib64/libguac-client-rdp.so | grep 'not found' && \
    systemctl enable cloud-init.target mycroft-growroot.service mycroft-metadata-block.service securesessiond.service guacd.service tomcat.service caddy.service bootc-fetch-apply-updates.timer && \
    firewall-offline-cmd --add-service=http --add-service=https && \
    systemctl set-default multi-user.target && \
    . /usr/lib/os-release && echo "Variant=Fedora $VARIANT $VERSION_ID" >> /etc/xdg/kcm-about-distrorc && \
    bootc container lint
