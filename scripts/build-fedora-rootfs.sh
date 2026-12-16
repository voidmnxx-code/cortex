#!/bin/bash
# build-fedora-rootfs.sh: builds the Fedora arm64 base system that Cortex unpacks on the phone.
#
# Needs: docker, hook-libs/libcortex-hook-arm64.so (built earlier), run from the repository root.
# Writes: app/src/main/assets/bootstrap-arm64.tar (patch-bootstrap-ld.py and zstd come after it).
#
# FEDORA_RELEASE picks the Fedora release (default 44: its glibc is 2.43, the one the hook library
# is tested against).
set -euo pipefail

FEDORA_RELEASE="${FEDORA_RELEASE:-44}"
HOOK_LIB="hook-libs/libcortex-hook-arm64.so"
OUT="app/src/main/assets/bootstrap-arm64.tar"

test -f "$HOOK_LIB" || { echo "ERROR: $HOOK_LIB not found"; exit 1; }
mkdir -p app/src/main/assets
rm -rf extra-rootfs
mkdir -p extra-rootfs/usr/bin extra-rootfs/usr/local/bin extra-rootfs/etc/profile.d \
    extra-rootfs/boot extra-rootfs/media extra-rootfs/mnt extra-rootfs/srv extra-rootfs/opt \
    extra-rootfs/run extra-rootfs/tmp extra-rootfs/etc/cortex/autostart

# ---- the files that are put over the image (extra-rootfs) -------------------------------------
if [ ! -s app/src/main/assets/cacert.pem ]; then
    curl -fsSL --retry 3 -o app/src/main/assets/cacert.pem https://curl.se/ca/cacert.pem
fi
grep -q "BEGIN CERTIFICATE" app/src/main/assets/cacert.pem
test "$(wc -c < app/src/main/assets/cacert.pem)" -gt 100000
# (the app's own copy of the bundle is the asset cacert.pem; Fedora's ca-certificates stays as it is.
# /etc/ssl/certs is a link in Fedora, so no certificate files are put over the image here)

# Cortex's environment for login shells
printf 'export DPKG_DEB_THREADS_MAX=1\nexport XZ_OPT=-T1\nexport XZ_DEFAULTS=-T1\nexport TAR_OPTIONS=--no-same-owner\nexport DEBIAN_FRONTEND=noninteractive\nexport DEBCONF_FRONTEND=noninteractive\nexport DEBCONF_NONINTERACTIVE_SEEN=true\nunset PREFIX\nexport GODEBUG=netdns=cgo\nshopt -s checkwinsize 2>/dev/null\nexport PATH="/home/.local/bin:$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"\nif [ -n "$CORTEX_ROOT" ]; then\n  export SSL_CERT_FILE="$CORTEX_ROOT/etc/ssl/certs/ca-certificates.crt"\n  export SSL_CERT_DIR="$CORTEX_ROOT/etc/ssl/certs:/system/etc/security/cacerts"\n  export CURL_CA_BUNDLE="$CORTEX_ROOT/etc/ssl/certs/ca-certificates.crt"\n  export NODE_EXTRA_CA_CERTS="$CORTEX_ROOT/etc/ssl/certs/ca-certificates.crt"\n  export REQUESTS_CA_BUNDLE="$CORTEX_ROOT/etc/ssl/certs/ca-certificates.crt"\nelse\n  export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt\n  export CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt\nfi\nexport TZDIR=/usr/share/zoneinfo\nif [ -d /etc/cortex/autostart ]; then\n  for s in /etc/cortex/autostart/*; do\n    if [ -f "$s" ]; then\n      sname="$(basename "$s")"\n      service "$sname" start >/dev/null 2>&1 || true\n    fi\n  done\nfi\n' > extra-rootfs/etc/profile.d/01cortex.sh

# Programs that packages call after an install and that cannot do anything here. /usr/sbin is a link
# to /usr/bin in Fedora, so they all go to /usr/bin (a directory over a link would not be unpacked)
printf '#!/bin/sh\nexit 101\n' > extra-rootfs/usr/bin/policy-rc.d
for tool in ldconfig start-stop-daemon systemd-machine-id-setup systemd-tmpfiles mandb \
            update-mime-database update-desktop-database install-info install-sgmlcatalog; do
    printf '#!/bin/sh\nexit 0\n' > extra-rootfs/usr/bin/$tool
done
cp app/src/main/assets/scripts/systemd-sysusers.sh extra-rootfs/usr/bin/systemd-sysusers
chmod 0755 extra-rootfs/usr/bin/*
chmod 0755 extra-rootfs/boot extra-rootfs/media extra-rootfs/mnt extra-rootfs/srv extra-rootfs/opt

# service, systemctl, xdg-open, su, sudoers, nano, mountpoint, machine-id...
bash scripts/setup-extra-rootfs.sh
# setup-extra-rootfs.sh also puts tools into usr/sbin: move them next to the others
if [ -d extra-rootfs/usr/sbin ]; then
    cp -a extra-rootfs/usr/sbin/. extra-rootfs/usr/bin/
    rm -rf extra-rootfs/usr/sbin
fi
# (Fedora's /etc/ssl/certs is a link: nothing may be put over it)
rm -rf extra-rootfs/dev extra-rootfs/bin extra-rootfs/sbin extra-rootfs/etc/ssl extra-rootfs/var/lib/ca-certificates-java 2>/dev/null || true

printf '127.0.0.1 localhost localhost.localdomain\n::1 localhost ip6-localhost ip6-loopback\n' > extra-rootfs/etc/hosts
printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\noptions timeout:1 attempts:2 rotate\n' > extra-rootfs/etc/resolv.conf
printf 'passwd:         files\ngroup:          files\nshadow:         files\ngshadow:        files\n\nhosts:          files dns\nnetworks:       files\n\nprotocols:      db files\nservices:       db files\nethers:         db files\nrpc:            db files\n' > extra-rootfs/etc/nsswitch.conf

# ---- the image ---------------------------------------------------------------------------------
IMAGE=""
for candidate in "registry.fedoraproject.org/fedora:${FEDORA_RELEASE}" "docker.io/library/fedora:${FEDORA_RELEASE}"; do
    if docker pull --platform linux/arm64 "$candidate"; then IMAGE="$candidate"; break; fi
done
test -n "$IMAGE" || { echo "ERROR: no Fedora $FEDORA_RELEASE arm64 image could be pulled"; exit 1; }
echo "Using $IMAGE"

CID=$(docker create --platform linux/arm64 "$IMAGE" sleep 3600)
trap 'docker rm -f "$CID" >/dev/null 2>&1 || true' EXIT
# The files go in as one tar stream owned by root (docker cp of a directory would keep the owner of the
# runner's user, and sudo and visudo refuse sudoers files that root does not own)
tar -C extra-rootfs --owner=0 --group=0 --numeric-owner -cf - . | docker cp - "$CID":/
tar --owner=0 --group=0 --numeric-owner --transform='s|.*|usr/lib/libcortex-hook.so|' -cf - "$HOOK_LIB" | docker cp - "$CID":/
docker start "$CID"

dx() { docker exec "$CID" "$@"; }

# glibc stays as the image has it: Cortex patches its three system call sites for Android's seccomp
# filter (patch-bootstrap-ld.py), and an update would bring the stock files back. dnf never touches
# these packages. (The matching glibc-devel comes as an overlay, like Ubuntu's libc6-dev did.)
dx sh -c 'mkdir -p /etc/dnf && cat >> /etc/dnf/dnf.conf << EOF
excludepkgs=glibc,glibc-common,glibc-minimal-langpack,glibc-langpack-*,glibc-all-langpacks,glibc-gconv-extra,glibc-devel,glibc-headers,glibc-static
install_weak_deps=False
fastestmirror=True
max_parallel_downloads=3
EOF'

# dnf finds the release number by asking rpm's database; on the phone that did not work and the
# repository addresses kept a literal $releasever (404). A variable file settles it.
dx sh -c "mkdir -p /etc/dnf/vars && printf '%s\\n' '${FEDORA_RELEASE}' > /etc/dnf/vars/releasever"

dx dnf -y --setopt=install_weak_deps=False install sudo gawk nano less hostname which findutils \
    shadow-utils passwd procps-ng ncurses
dx dnf -y --setopt=install_weak_deps=False upgrade --refresh

# The one user, as in the Ubuntu image: cortex, uid 1000, home /home; root's home is /root
dx sh -c '
set -e
chown 0:0 /etc/sudoers /etc/sudoers.d /etc/sudoers.d/* 2>/dev/null || true
mkdir -p /home /root /etc/sudoers.d
chmod 0700 /home /root
awk -F: -v OFS=: "BEGIN{print \"root:x:0:0:root:/root:/bin/bash\"} \$1!=\"root\" && \$1!=\"cortex\" {print} END{print \"cortex:x:1000:1000:Cortex:/home:/bin/bash\"}" /etc/passwd > /etc/passwd.new && mv /etc/passwd.new /etc/passwd
awk -F: -v OFS=: "\$1==\"cortex\" {next} {print} END{print \"cortex:x:1000:\"}" /etc/group > /etc/group.new && mv /etc/group.new /etc/group
if [ -f /etc/shadow ]; then
  awk -F: -v OFS=: "\$1==\"cortex\" {next} {print} END{print \"cortex:*:19000:0:99999:7:::\"}" /etc/shadow > /etc/shadow.new && mv /etc/shadow.new /etc/shadow
  chmod 0640 /etc/shadow
fi
chmod 0644 /etc/passwd /etc/group
chown 1000:1000 /home
printf "localhost\n" > /etc/hostname && chmod 0644 /etc/hostname
printf "cortex ALL=(ALL:ALL) NOPASSWD: ALL\n" > /etc/sudoers.d/cortex
chmod 0440 /etc/sudoers.d/cortex /etc/sudoers
visudo -c
'

# Cortex looks for the libraries in the Debian-style directories (hook, ld.so search path, scripts).
# Fedora keeps them in /usr/lib64: the Debian-style directory leads there, so both are the same files.
dx sh -c '
set -eux
[ -e /usr/lib/aarch64-linux-gnu ] || ln -s ../lib64 /usr/lib/aarch64-linux-gnu
# Where Fedora keeps the loader (usr/lib or usr/lib64): the other directory gets a link to it
ls -l /usr/lib/ld-linux-aarch64.so.1 /usr/lib64/ld-linux-aarch64.so.1 /lib/ld-linux-aarch64.so.1 /lib64/ld-linux-aarch64.so.1 || true
if [ ! -e /usr/lib64/ld-linux-aarch64.so.1 ]; then ln -s ../lib/ld-linux-aarch64.so.1 /usr/lib64/ld-linux-aarch64.so.1; fi
if [ ! -e /usr/lib/ld-linux-aarch64.so.1 ]; then ln -s ../lib64/ld-linux-aarch64.so.1 /usr/lib/ld-linux-aarch64.so.1; fi
test -e /usr/lib/aarch64-linux-gnu/libc.so.6
test -e /usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1
test -x /usr/bin/bash
test -x /usr/bin/dnf
test -x /usr/bin/rpm
id --version | head -1
'

# Cortex's environment points at ca-certificates.crt (the Debian name): the same bundle under it
# The minimal image has no extracted bundle: ca-certificates makes it, and the app's own bundle
# (cacert.pem) is the fallback if that does not work in the container
dx dnf -y --setopt=install_weak_deps=False install ca-certificates
dx sh -c 'update-ca-trust extract || true'
docker cp app/src/main/assets/cacert.pem "$CID":/tmp/cacert.pem
dx sh -c '
set -eux
mkdir -p /etc/pki/tls/certs
if [ ! -s /etc/pki/tls/certs/ca-bundle.crt ]; then cp /tmp/cacert.pem /etc/pki/tls/certs/ca-bundle.crt; fi
cp -L /etc/pki/tls/certs/ca-bundle.crt /etc/pki/tls/certs/ca-certificates.crt
chown 0:0 /etc/pki/tls/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt 2>/dev/null || true
rm -f /tmp/cacert.pem
ls -l /etc/ssl/certs /etc/pki/tls/certs | head -20
'

dx dnf clean all
dx sh -c 'rm -rf /var/cache/libdnf5/* /var/cache/dnf/* /var/log/dnf5.log* /var/log/hawkey.log /tmp/* 2>/dev/null || true'
docker stop "$CID" >/dev/null
docker export "$CID" > "$OUT"
ls -lh "$OUT"
echo "Fedora $FEDORA_RELEASE base system written to $OUT"
