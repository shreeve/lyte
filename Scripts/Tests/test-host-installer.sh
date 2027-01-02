#!/usr/bin/env bash
# Exercise the image-consuming installer and uninstaller under a private HOME
# and install root: no sudo, no systemd, no real home. Identity files at both
# the XDG and the pre-XDG location must survive every step byte-for-byte.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
installer="$repo_root/Host/Scripts/install-host.sh"
uninstaller="$repo_root/Host/Scripts/uninstall-host.sh"
verify_script="$repo_root/Host/Scripts/verify-host-image.sh"
source "$repo_root/Scripts/lib/assert.sh"
source "$repo_root/Scripts/lib/sha256.sh"

file_mode() {
    if stat -f '%Lp' "$1" >/dev/null 2>&1; then
        stat -f '%Lp' "$1"
    else
        stat -c '%a' "$1"
    fi
}

identity_fingerprint() {
    local home="$1" file
    for file in \
        "$home/.config/lyte/noise_static.key" \
        "$home/.config/lyte/paired_clients" \
        "$home/.config/lyte-host/noise_static.key" \
        "$home/.config/lyte-host/paired_clients"
    do
        printf '%s %s %s\n' "$file" "$(lyte_sha256 "$file")" "$(file_mode "$file")"
    done
}

# expect_mode PATH MODE: PATH has octal permission bits MODE.
expect_mode() {
    local mode
    mode="$(file_mode "$1")"
    [[ "$mode" == "$2" ]] || fail "$1 has mode $mode; want $2"
}

# Runs the rendered unit's ExecStart script the way systemd would (with
# "$$" unescaped), against the active link under install root $2, with
# LYTE_HOST_ARGS $3.
run_exec_start() {
    local unit="$1" root="$2" args="$3" script
    script="$(sed -n "s|^ExecStart=/bin/sh -c '\(.*\)'\$|\1|p" "$unit")"
    [[ -n "$script" ]] || fail "unit has no /bin/sh ExecStart"
    script="${script//\$\$/\$}"
    script="${script//\/usr\/local\/lib\/lyte\//$root/usr/local/lib/lyte/}"
    LYTE_HOST_ARGS="$args" /bin/sh -c "$script"
}

# $1: image; $2: 1 to also run the unit's ExecStart (fake binaries only —
# never on a real host binary).
exercise_image() {
    local image="$1" run_exec="${2:-0}"
    local scratch install_root home fake_systemctl systemctl_log unit
    local identity_before config_before conf log_dir
    "$verify_script" "$image"
    scratch="$(mktemp -d -t lyte-host-installer-test.XXXXXX)"
    scratch="$(cd "$scratch" && pwd -P)"
    install_root="$scratch/root"
    home="$scratch/home"
    mkdir -p "$install_root" "$home/.config/lyte" "$home/.config/lyte-host"
    printf 'new identity\n' > "$home/.config/lyte/noise_static.key"
    printf 'new paired\n' > "$home/.config/lyte/paired_clients"
    printf 'legacy identity\n' > "$home/.config/lyte-host/noise_static.key"
    printf 'legacy paired\n' > "$home/.config/lyte-host/paired_clients"
    chmod 0600 "$home/.config/lyte/"* "$home/.config/lyte-host/"*
    identity_before="$(identity_fingerprint "$home")"
    expect_identity() {
        [[ "$identity_before" == "$(identity_fingerprint "$home")" ]] \
            || fail "host identity changed"
    }
    systemctl_log="$scratch/systemctl.log"
    fake_systemctl="$scratch/systemctl"
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'printf '\''%s\n'\'' "$*" >> "$LYTE_SYSTEMCTL_LOG"' \
        '[[ "${1:-}" != is-active ]]' > "$fake_systemctl"
    chmod 0755 "$fake_systemctl"
    unit="$install_root/etc/systemd/system/lyte-host.service"
    conf="$install_root/etc/lyte/host.conf"
    lib="$install_root/usr/local/lib/lyte"

    run_installer() {
        env -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_DATA_HOME \
            HOME="$home" \
            LYTE_INSTALL_ROOT="$install_root" \
            LYTE_SYSTEMCTL="$fake_systemctl" \
            LYTE_SYSTEMCTL_LOG="$systemctl_log" \
            LYTE_SEAT_USER=lyte-test-user \
            LYTE_SEAT_UID=4242 \
            "$@"
    }

    LYTE_ADVERTISE_INTERFACE=en-test0 run_installer "$installer" "$image" >/dev/null

    # The binary is a root-owned version behind the link the unit executes;
    # nothing the service runs or reads its arguments from is in HOME.
    [[ -L "$lib/lyte-host" ]] || fail "no deployed link"
    cmp "$image/bin/lyte-host" "$lib/lyte-host"
    cmp "$image/bin/lyte-host" "$install_root/usr/local/bin/lyte-host"
    case "$(readlink "$lib/lyte-host")" in
        "$lib/versions/"*/lyte-host) ;;
        *) fail "link escapes the versions directory" ;;
    esac
    cmp "$image/doc/MANIFEST.sha256" \
        "$install_root/usr/local/share/doc/lyte/MANIFEST.sha256"
    [[ ! -e "$home/.local/bin" && ! -e "$home/.local/share" ]] \
        || fail "the install wrote a binary or payload into HOME"
    [[ ! -e "$home/.config/lyte/host.conf" ]] \
        || fail "the install seeded a conf in HOME"
    expect_mode "$conf" 644
    expect_mode "$home/.config/lyte" 700
    expect_mode "$home/.local/state/lyte" 700
    expect_mode "$unit" 644
    grep -Fq -- '--advertise-interface en-test0' "$conf"

    # The unit names the real home: systemd's %h would be /root here.
    grep -Fxq 'User=lyte-test-user' "$unit"
    grep -Fxq 'EnvironmentFile=/etc/lyte/host.conf' "$unit"
    grep -Fxq "Environment=XDG_CONFIG_HOME=$home/.config" "$unit"
    grep -Fxq "Environment=XDG_STATE_HOME=$home/.local/state" "$unit"
    grep -Fxq 'Environment=XDG_RUNTIME_DIR=/run/user/4242' "$unit"
    grep -Fq "exec /usr/local/lib/lyte/lyte-host \$\$LYTE_HOST_ARGS >> \"\$\$log\" 2>&1" "$unit"
    grep -Fq "log=$home/.local/state/lyte/host.log;" "$unit"
    grep -Fxq 'AmbientCapabilities=CAP_SYS_ADMIN' "$unit"
    grep -Fxq 'LimitRTPRIO=50' "$unit"
    if grep -vE '^#' "$unit" \
        | grep -nE '@[A-Z_]+@|%|/tmp/lyte-host-session|/etc/lyte/lyte-host|/usr/local/bin|\.local/bin'
    then
        fail "unit kept a token, a specifier, or a pre-XDG path"
    fi
    grep -Fxq 'daemon-reload' "$systemctl_log"
    grep -Fxq 'enable lyte-host.service' "$systemctl_log"
    grep -Fxq 'is-active --quiet lyte-host.service' "$systemctl_log"
    if grep -nE '(^| )(start|restart)( |$)' "$systemctl_log"; then
        fail "installer started or restarted the service"
    fi

    if (( run_exec )); then
        log_dir="$home/.local/state/lyte"
        args="--wire-listen 41151 --no-audio"
        HOME="$home" run_exec_start "$unit" "$install_root" "$args"
        grep -Fxq 'fake-host --wire-listen 41151 --no-audio' "$log_dir/host.log" \
            || fail "ExecStart did not run the host with LYTE_HOST_ARGS"
        expect_mode "$log_dir/host.log" 600
        # Over 64 MiB rotates to host.log.1 at the next start.
        dd if=/dev/null of="$log_dir/host.log" bs=1024 seek=65537 2>/dev/null
        HOME="$home" run_exec_start "$unit" "$install_root" "$args"
        [[ "$(wc -c < "$log_dir/host.log.1" | tr -d ' ')" == $((65537 * 1024)) ]] \
            || fail "oversized log was not rotated"
        grep -Fxq 'fake-host --wire-listen 41151 --no-audio' "$log_dir/host.log"
        [[ "$(wc -l < "$log_dir/host.log" | tr -d ' ')" == 1 ]] \
            || fail "the rotated log was not restarted"
        HOME="$home" run_exec_start "$unit" "$install_root" "$args"
        [[ "$(wc -l < "$log_dir/host.log" | tr -d ' ')" == 2 ]] \
            || fail "a small log was rotated"
        # A word of LYTE_HOST_ARGS never globs against the file system.
        HOME="$home" run_exec_start "$unit" "$install_root" "--drm-device /*"
        grep -Fxq 'fake-host --drm-device /*' "$log_dir/host.log" \
            || fail "LYTE_HOST_ARGS was glob-expanded"
    fi

    # A reinstall refreshes the product but never the operator's conf.
    printf '# operator marker\n' >> "$conf"
    chmod 0600 "$conf"
    config_before="$(lyte_sha256 "$conf")"
    LYTE_ADVERTISE_INTERFACE=en-other0 run_installer "$installer" "$image" >/dev/null
    [[ "$config_before" == "$(lyte_sha256 "$conf")" ]] \
        || fail "a reinstall rewrote the operator's conf"
    expect_mode "$conf" 600
    expect_identity

    run_installer "$uninstaller" >/dev/null
    [[ ! -e "$lib" ]] || fail "uninstall left the root-owned versions"
    [[ ! -L "$install_root/usr/local/bin/lyte-host" ]] \
        || fail "uninstall left the lyte-host command"
    [[ ! -e "$install_root/usr/local/share/doc/lyte" ]] \
        || fail "uninstall left the legal payload"
    [[ ! -e "$unit" ]] || fail "uninstall left the unit"
    [[ -f "$conf" ]] || fail "uninstall without --purge removed the conf"
    grep -Fxq 'disable --now lyte-host.service' "$systemctl_log"
    expect_identity

    LYTE_ADVERTISE_INTERFACE=en-test0 run_installer "$installer" "$image" >/dev/null
    run_installer "$uninstaller" --purge >/dev/null
    [[ ! -e "$conf" ]] || fail "--purge kept the conf"
    expect_identity

    # An earlier install's knobs seed the root-owned conf and stay put.
    printf 'LYTE_HOST_ARGS=--wire-listen 41151 --advertise-interface legacy0\n' \
        > "$home/.config/lyte/host.conf"
    chmod 0600 "$home/.config/lyte/host.conf"
    legacy_before="$(lyte_sha256 "$home/.config/lyte/host.conf")"
    run_installer "$installer" "$image" >/dev/null
    cmp "$home/.config/lyte/host.conf" "$conf" \
        || fail "the root-owned conf was not seeded from the earlier one"
    expect_mode "$conf" 644
    [[ "$legacy_before" == "$(lyte_sha256 "$home/.config/lyte/host.conf")" ]] \
        || fail "the migration changed the earlier conf"
    run_installer "$uninstaller" >/dev/null
    expect_identity

    # XDG base directories carry through to the unit.
    env HOME="$home" \
        XDG_CONFIG_HOME="$scratch/xdg-config" \
        XDG_STATE_HOME="$scratch/xdg-state" \
        LYTE_INSTALL_ROOT="$install_root" \
        LYTE_SYSTEMCTL="$fake_systemctl" \
        LYTE_SYSTEMCTL_LOG="$systemctl_log" \
        LYTE_ADVERTISE_INTERFACE=en-test0 \
        "$installer" "$image" >/dev/null
    grep -Fxq "Environment=XDG_CONFIG_HOME=$scratch/xdg-config" "$unit"
    grep -Fxq "Environment=XDG_STATE_HOME=$scratch/xdg-state" "$unit"
    expect_identity

    find "$scratch" -xdev -depth -delete
    echo "host installer tests PASSED"
}

self_test() {
    local scratch image corrupt empty_root unsafe_home
    scratch="$(mktemp -d -t lyte-host-installer-self-test.XXXXXX)"
    self_test_scratch="$scratch"
    cleanup_self_test() { find "$self_test_scratch" -xdev -depth -delete; }
    trap cleanup_self_test EXIT
    image="$scratch/image"
    "$repo_root/Scripts/Tests/test-host-package-image.sh" --stage "$scratch" \
        >/dev/null
    exercise_image "$image" 1

    # A corrupt image installs nothing, anywhere.
    corrupt="$scratch/corrupt"
    cp -R "$image" "$corrupt"
    printf 'corruption\n' >> "$corrupt/etc/host.conf"
    empty_root="$scratch/empty-root"
    mkdir -p "$empty_root/root" "$empty_root/home"
    if HOME="$empty_root/home" LYTE_INSTALL_ROOT="$empty_root/root" \
        "$installer" "$corrupt" >/dev/null 2>&1
    then
        fail "corrupt image was installed"
    fi
    [[ -z "$(find "$empty_root" -mindepth 2 -print -quit)" ]] \
        || fail "a corrupt image installed files"

    # A home the unit cannot carry verbatim is refused before any change.
    unsafe_home="$scratch/home with space"
    mkdir -p "$unsafe_home"
    if HOME="$unsafe_home" LYTE_INSTALL_ROOT="$empty_root/root" \
        "$installer" "$image" >/dev/null 2>&1
    then
        fail "unit-unsafe home was accepted"
    fi
    [[ -z "$(find "$unsafe_home" "$empty_root" -mindepth 2 -print -quit)" ]] \
        || fail "a unit-unsafe home installed files"

    "$repo_root/Scripts/Tests/test-host-deploy.sh"
    cleanup_self_test
    trap - EXIT
    echo "host installer self-test PASSED"
}

case "${1:-}" in
    --self-test) self_test ;;
    '') echo "usage: Scripts/Tests/test-host-installer.sh IMAGE|--self-test" >&2; exit 64 ;;
    *) exercise_image "$1" 0 ;;
esac
