# syntax=docker/dockerfile:1
ARG UBUNTU_IMAGE=ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
FROM ${UBUNTU_IMAGE}

ENV container=docker \
    DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        dbus \
        iproute2 \
        openssl \
        procps \
        python3 \
        rsync \
        systemd \
        systemd-sysv \
        tzdata \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl mask \
        dev-hugepages.mount \
        getty.target \
        sys-fs-fuse-connections.mount \
        systemd-remount-fs.service \
        systemd-modules-load.service \
    && rm -f /etc/machine-id \
    && touch /etc/machine-id

COPY install.sh versions.conf lnmp.conf /opt/lnmp-stack-candidate/
COPY conf /opt/lnmp-stack-candidate/conf
COPY lib /opt/lnmp-stack-candidate/lib
COPY systemd /opt/lnmp-stack-candidate/systemd
COPY tools /opt/lnmp-stack-candidate/tools
COPY tests /opt/lnmp-stack-candidate/tests
WORKDIR /opt/lnmp-stack-candidate

RUN chmod 0755 \
    tests/integration/upgrade/prepare-release.sh \
    tests/integration/upgrade/verify-upgrade.sh \
    tests/integration/upgrade/after-reboot.sh

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
