# syntax=docker/dockerfile:1
FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

ENV container=docker \
    DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        dbus \
        iproute2 \
        nftables \
        openssl \
        procps \
        python3 \
        systemd \
        shellcheck \
        systemd-sysv \
        ufw \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl mask \
        dev-hugepages.mount \
        sys-fs-fuse-connections.mount \
        systemd-remount-fs.service \
        systemd-modules-load.service \
    && rm -f /etc/machine-id \
    && touch /etc/machine-id

COPY install.sh versions.conf lnmp.conf /opt/lnmp-stack/
COPY conf /opt/lnmp-stack/conf
COPY lib /opt/lnmp-stack/lib
COPY systemd /opt/lnmp-stack/systemd
COPY tools /opt/lnmp-stack/tools
COPY tests /opt/lnmp-stack/tests
WORKDIR /opt/lnmp-stack

RUN chmod 0755 \
    /opt/lnmp-stack/tests/integration/systemd/run.sh \
    /opt/lnmp-stack/tests/integration/systemd/verify.sh

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
