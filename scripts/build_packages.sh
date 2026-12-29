#!/usr/bin/env bash
# Build release packages locally. The same file is used by ecu-, gps-,
# sensors-, can-to-mqtt and io-to-net; project details are in package.env.
#
#   scripts/build_packages.sh                      every platform of the project
#   scripts/build_packages.sh linux-arm64 mac-x64  only these targets
#
# Targets: linux-x64 linux-arm64 mac-x64 mac-arm64 windows-x64
# Output:  release/<version>/ with .deb .rpm .tar.gz .zip and SHA256SUMS
#
# Needs: rustup, python3, dpkg-deb, rpmbuild, zig + cargo-zigbuild (Linux),
#        mingw-w64 (Windows), macOS (Mac targets).
#   brew install dpkg rpm zig cargo-zigbuild mingw-w64
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
PROJECT_DIR=$PWD
log() { echo "[build] $*" >&2; }
die() { echo "[build] $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is missing: brew install $2"; }

case "${1:-}" in -h|--help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;; esac

# rustup provides the standard libraries for the cross targets.
if command -v rustup >/dev/null 2>&1; then
    PATH="$(dirname "$(rustup which cargo)"):$PATH"
    export PATH
fi

# Project settings, see package.env.
SERVICE_GROUPS=""; EXTRA_DOCS=""; CARGO_FEATURES=""; UNIT_EDIT=""; SERVICE_KEPT_SINCE=""
# shellcheck source=/dev/null
. scripts/package.env
VERSION=$(sed -n 's/^version *= *"\(.*\)"/\1/p' Cargo.toml | head -1)
URL=$(sed -n 's/^repository *= *"\(.*\)"/\1/p' Cargo.toml | head -1)
URL=${URL:-https://github.com/askrejans/$NAME}
MAINTAINER="G86 Racing <api@g86racing.com>"
OUT="$PROJECT_DIR/release/$VERSION"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/$NAME-package.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

triple_of() {
    case "$1" in
        linux-x64)   echo x86_64-unknown-linux-gnu ;;
        linux-arm64) echo aarch64-unknown-linux-gnu ;;
        mac-x64)     echo x86_64-apple-darwin ;;
        mac-arm64)   echo aarch64-apple-darwin ;;
        windows-x64) echo x86_64-pc-windows-gnu ;;
        *) die "Unknown target '$1'. Use: linux-x64 linux-arm64 mac-x64 mac-arm64 windows-x64" ;;
    esac
}

# Compile one target and copy the program to $WORK/<target>/.
compile() {
    local target=$1 triple program=$NAME args
    triple=$(triple_of "$target")
    args=(--release --locked --bin "$NAME" --target-dir "$PROJECT_DIR/target")
    [[ -n $CARGO_FEATURES ]] && args+=(--features "$CARGO_FEATURES")
    rustup target add "$triple" >/dev/null 2>&1 || true
    log "Compiling $NAME $VERSION for $target"
    case "$target" in
        # glibc 2.28 covers Debian 10, Ubuntu 20.04, RHEL 8 and newer.
        linux-*)
            need zig zig; need cargo-zigbuild cargo-zigbuild
            cargo zigbuild "${args[@]}" --target "$triple.2.28" >&2 ;;
        mac-*)
            MACOSX_DEPLOYMENT_TARGET=13.0 cargo build "${args[@]}" --target "$triple" >&2 ;;
        windows-*)
            need x86_64-w64-mingw32-gcc mingw-w64; program=$NAME.exe
            CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc \
                cargo build "${args[@]}" --target "$triple" >&2 ;;
    esac
    mkdir -p "$WORK/$target"
    cp "$PROJECT_DIR/target/$triple/release/$program" "$WORK/$target/$program"
    python3 scripts/third_party_licenses.py "$triple" "$CARGO_FEATURES" > "$WORK/$target/THIRD_PARTY_LICENSES.txt"
}

# Portable archive: program, example config, licences.
archive() {
    local target=$1 label=$2 dir
    dir="$WORK/archive/${NAME}_${VERSION}_$label"
    mkdir -p "$dir"
    cp "$WORK/$target/"* "$dir/"
    cp "$EXAMPLE_CONFIG" "$dir/$CONFIG_NAME.example"
    # shellcheck disable=SC2086
    cp "$LICENSE_FILE" README.md CHANGELOG.md $EXTRA_DOCS "$dir/"
    if [[ $target == windows-* ]]; then
        rm -f "$OUT/${dir##*/}.zip"
        (cd "$dir" && zip -qr "$OUT/${dir##*/}.zip" .)
    else
        [[ $target == linux-* ]] && write_unit "$dir/$NAME.service"
        # Homebrew expects the files at the top of the archive.
        COPYFILE_DISABLE=1 tar -czf "$OUT/${dir##*/}.tar.gz" -C "$dir" .
    fi
}

write_unit() { sed "${UNIT_EDIT:-;}" "$SERVICE_FILE" > "$1"; }

# Shared by the DEB and RPM maintainer scripts.
setup_script() {
    cat <<SETUP
for group in $SERVICE_GROUPS; do
    getent group "\$group" >/dev/null || groupadd --system "\$group"
done
getent passwd $SERVICE_USER >/dev/null || \\
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin $SERVICE_USER
for group in $SERVICE_GROUPS; do usermod -aG "\$group" $SERVICE_USER; done
if [ ! -e /etc/$NAME/$CONFIG_NAME ]; then
    install -o root -g "\$(id -gn $SERVICE_USER)" -m 0640 /etc/$NAME/$CONFIG_NAME.example /etc/$NAME/$CONFIG_NAME
fi
SETUP
}
first_install_note() {
    cat <<NOTE
    echo "$NAME is installed."
    echo "  Settings: sudo nano /etc/$NAME/$CONFIG_NAME"
    echo "  Start:    sudo systemctl enable --now $NAME"
    echo "  Logs:     journalctl -u $NAME -f"
NOTE
}

stage_linux() {
    local target=$1 root=$2
    install -d "$root/usr/bin" "$root/usr/lib/systemd/system" "$root/etc/$NAME" "$root/usr/share/doc/$NAME"
    install -m 0755 "$WORK/$target/$NAME" "$root/usr/bin/$NAME"
    write_unit "$root/usr/lib/systemd/system/$NAME.service"
    install -m 0644 "$EXAMPLE_CONFIG" "$root/etc/$NAME/$CONFIG_NAME.example"
    install -m 0644 "$LICENSE_FILE" "$root/usr/share/doc/$NAME/copyright"
    # shellcheck disable=SC2086
    install -m 0644 "$WORK/$target/THIRD_PARTY_LICENSES.txt" $EXTRA_DOCS "$root/usr/share/doc/$NAME/"
}

deb() {
    local target=$1 arch root
    need dpkg-deb dpkg
    [[ $target == *-x64 ]] && arch=amd64 || arch=arm64
    root="$WORK/deb-$arch"
    stage_linux "$target" "$root"
    install -d "$root/DEBIAN"
    cat > "$root/DEBIAN/control" <<CONTROL
Package: $NAME
Version: $VERSION
Architecture: $arch
Depends: libc6 (>= 2.28), passwd
Maintainer: $MAINTAINER
Section: misc
Priority: optional
Homepage: $URL
Description: $SUMMARY
$(printf '%s\n' "$DESCRIPTION" | sed 's/^/ /')
CONTROL
    cat > "$root/DEBIAN/postinst" <<POSTINST
#!/bin/sh
set -e
[ "\$1" = configure ] || exit 0
configured=no; [ ! -e /etc/$NAME/$CONFIG_NAME ] || configured=yes
$(setup_script)
if [ -d /run/systemd/system ]; then
    systemctl daemon-reload
    if [ -n "\$2" ]; then
        # Packages before $SERVICE_KEPT_SINCE stopped and disabled the service on upgrade.
        if [ \$configured = yes ] && [ -n "$SERVICE_KEPT_SINCE" ] && dpkg --compare-versions "\$2" lt "$SERVICE_KEPT_SINCE"; then
            systemctl enable --now $NAME.service || true
        else
            systemctl try-restart $NAME.service || true
        fi
    fi
fi
if [ -z "\$2" ]; then
$(first_install_note)
fi
POSTINST
    # An upgrade must not stop or disable a running bridge.
    cat > "$root/DEBIAN/prerm" <<PRERM
#!/bin/sh
set -e
if [ "\$1" = remove ] && [ -d /run/systemd/system ]; then
    systemctl disable --now $NAME.service || true
fi
PRERM
    cat > "$root/DEBIAN/postrm" <<POSTRM
#!/bin/sh
set -e
[ "\$1" != purge ] || rm -rf /etc/$NAME
[ ! -d /run/systemd/system ] || systemctl daemon-reload || true
POSTRM
    chmod 0755 "$root/DEBIAN/postinst" "$root/DEBIAN/prerm" "$root/DEBIAN/postrm"
    dpkg-deb --root-owner-group --build "$root" "$OUT/${NAME}_${VERSION}_$arch.deb" >&2
}

rpm_package() {
    local target=$1 arch root top true_bin
    need rpmbuild rpm
    [[ $target == *-x64 ]] && arch=x86_64 || arch=aarch64
    root="$WORK/rpm-root-$arch"; top="$WORK/rpm-$arch"; true_bin=$(command -v true)
    stage_linux "$target" "$root"
    mkdir -p "$top"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}
    cat > "$top/SPECS/$NAME.spec" <<SPEC
Name: $NAME
Version: $VERSION
Release: 1
Summary: $SUMMARY
License: $LICENSE
URL: $URL
AutoReqProv: no
Requires: glibc >= 2.28
Requires(pre): shadow-utils
%description
$DESCRIPTION
%install
mkdir -p %{buildroot}
cp -a "$root/." %{buildroot}/
%post
$(setup_script)
if [ -d /run/systemd/system ]; then systemctl daemon-reload || :; fi
if [ "\$1" = 1 ]; then
$(first_install_note)
fi
%preun
if [ "\$1" = 0 ] && [ -d /run/systemd/system ]; then systemctl disable --now $NAME.service || :; fi
%postun
if [ -d /run/systemd/system ]; then
    systemctl daemon-reload || :
    if [ "\$1" -ge 1 ]; then systemctl try-restart $NAME.service || :; fi
fi
%files
%defattr(-,root,root,-)
/usr/bin/$NAME
/usr/lib/systemd/system/$NAME.service
%dir /etc/$NAME
/etc/$NAME/$CONFIG_NAME.example
%license /usr/share/doc/$NAME/copyright
/usr/share/doc/$NAME
SPEC
    # Format 4: RHEL and Fedora cannot read repository signatures of format 6.
    rpmbuild --quiet --target "$arch-linux" --define "_rpmformat 4" --define "_topdir $top" --define "__strip $true_bin" \
        --define "__os_install_post $true_bin" -bb "$top/SPECS/$NAME.spec" >&2
    find "$top/RPMS" -name '*.rpm' -exec cp {} "$OUT/" \;
}

[[ $# -gt 0 ]] && TARGETS="$*"
for target in $TARGETS; do
    compile "$target"
    case "$target" in
        linux-x64)   archive "$target" linux-x86_64; deb "$target"; rpm_package "$target" ;;
        linux-arm64) archive "$target" linux-arm64;  deb "$target"; rpm_package "$target" ;;
        mac-x64)     archive "$target" macos-x86_64 ;;
        mac-arm64)   archive "$target" macos-arm64 ;;
        windows-x64) archive "$target" windows-x64 ;;
    esac
done

(cd "$OUT" && rm -f SHA256SUMS && shasum -a 256 -- *.* > "$WORK/SHA256SUMS" && mv "$WORK/SHA256SUMS" .)
log "Packages in release/$VERSION:"
(cd "$OUT" && ls -1 >&2)
