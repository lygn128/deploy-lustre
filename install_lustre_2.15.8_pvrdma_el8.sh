#!/usr/bin/env bash
#
# Install the custom Lustre 2.15.8 VMware PVRDMA compatibility RPMs produced by
# build_lustre_2.15.8_pvrdma_el8.sh.
#
# The script:
#   - verifies the custom RPM name, version, release and target kernel
#   - refuses to proceed while a Lustre filesystem/target is mounted
#   - unloads the currently running Lustre/LNet modules when necessary
#   - upgrades the four server runtime packages as one transaction
#   - runs depmod and, unless --install-only is used, reloads PVRDMA and Lustre
#
# It never formats, mounts, unmounts or modifies a data device.
#

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
readonly LUSTRE_VERSION="2.15.8"
readonly CUSTOM_RELEASE="2.pvrdma128.el8"
readonly TARGET_KERNEL="4.18.0-553.82.1.el8_lustre.x86_64"

RPM_DIR=""
IFACE="ens34f0"
INSTALL_ONLY=0

RPM_KMOD_LUSTRE=""
RPM_KMOD_LUSTRE_LDISKFS=""
RPM_LUSTRE=""
RPM_LUSTRE_LDISKFS_MOUNT=""

readonly -a RUNTIME_PACKAGES=(
    kmod-lustre
    kmod-lustre-osd-ldiskfs
    lustre
    lustre-osd-ldiskfs-mount
)
readonly -a LUSTRE_MODULES=(
    osd_ldiskfs
    ofd
    osp
    ost
    mgs
    mdt
    mdd
    lod
    lfsck
    lustre
    mgc
    mdc
    osc
    lov
    lmv
    fld
    fid
    lquota
    ptlrpc
    obdclass
    ko2iblnd
    ksocklnd
    lnet
    libcfs
)

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

on_error() {
    local rc=$?
    printf '[ERROR] Command failed at line %s (exit %s): %s\n' \
        "${BASH_LINENO[0]:-unknown}" "$rc" "${BASH_COMMAND:-unknown}" >&2
    exit "$rc"
}
trap on_error ERR

usage() {
    cat <<EOF_USAGE
Usage:
  sudo ./${SCRIPT_NAME} --rpm-dir DIR [options]

Required:
  --rpm-dir DIR          Directory containing the custom RPMs, or the rpmbuild
                         root containing RPMS/x86_64.

Options:
  --iface IFACE          PVRDMA-associated network interface.
                         Default: ${IFACE}

  --install-only         Install RPMs and run depmod, but do not unload/reload
                         PVRDMA and Lustre modules after the installation.

  -h, --help             Show this help.

Examples:
  sudo ./${SCRIPT_NAME} \\
    --rpm-dir /mnt/sdb/xx/rpmbuild \\
    --iface ens34f0

  sudo ./${SCRIPT_NAME} \\
    --rpm-dir /root/lustre-${LUSTRE_VERSION}-pvrdma128-rpms \\
    --install-only

The normal installation upgrades these four packages together:
  kmod-lustre
  kmod-lustre-osd-ldiskfs
  lustre
  lustre-osd-ldiskfs-mount

The script refuses to run while any Lustre filesystem or target is mounted.
EOF_USAGE
}

parse_args() {
    while (($#)); do
        case "$1" in
            --rpm-dir)
                [[ $# -ge 2 ]] || die "--rpm-dir requires a value"
                RPM_DIR="$2"
                shift 2
                ;;
            --iface)
                [[ $# -ge 2 ]] || die "--iface requires a value"
                IFACE="$2"
                shift 2
                ;;
            --install-only)
                INSTALL_ONLY=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown argument: $1"
                ;;
        esac
    done
}

require_root() {
    [[ ${EUID} -eq 0 ]] || die "Run this script as root or with sudo."
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

check_os() {
    local distro_id distro_version

    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    # shellcheck disable=SC1091
    source /etc/os-release

    distro_id="${ID:-unknown}"
    distro_version="${VERSION_ID:-unknown}"

    case "$distro_id" in
        rhel|rocky|almalinux|ol) ;;
        *)
            die "Supported systems: RHEL/Rocky/AlmaLinux/Oracle Linux 8.10; detected ID=${distro_id}"
            ;;
    esac

    [[ "$distro_version" == "8.10" ]] || die \
        "EL 8.10 is required; detected VERSION_ID=${distro_version}"
    [[ "$(uname -m)" == "x86_64" ]] || die "Only x86_64 is supported"
}

validate_inputs() {
    [[ -n "$RPM_DIR" ]] || die "--rpm-dir is required"
    [[ -d "$RPM_DIR" ]] || die "RPM directory does not exist: $RPM_DIR"
    RPM_DIR="$(cd "$RPM_DIR" && pwd -P)"

    [[ "$IFACE" =~ ^[A-Za-z0-9_.:-]+$ ]] || die \
        "Invalid network interface name: $IFACE"

    if (( INSTALL_ONLY == 0 )); then
        [[ "$(uname -r)" == "$TARGET_KERNEL" ]] || die \
            "Module reload requires running kernel ${TARGET_KERNEL}; current kernel is $(uname -r)"
        [[ -d "/sys/class/net/${IFACE}" ]] || die \
            "Network interface does not exist: $IFACE"
    fi
}

set_rpm_path() {
    local package=$1
    local path=$2

    case "$package" in
        kmod-lustre)
            RPM_KMOD_LUSTRE="$path"
            ;;
        kmod-lustre-osd-ldiskfs)
            RPM_KMOD_LUSTRE_LDISKFS="$path"
            ;;
        lustre)
            RPM_LUSTRE="$path"
            ;;
        lustre-osd-ldiskfs-mount)
            RPM_LUSTRE_LDISKFS_MOUNT="$path"
            ;;
        *)
            die "Internal error: unsupported package name: $package"
            ;;
    esac
}

get_rpm_path() {
    local package=$1

    case "$package" in
        kmod-lustre)
            printf '%s\n' "$RPM_KMOD_LUSTRE"
            ;;
        kmod-lustre-osd-ldiskfs)
            printf '%s\n' "$RPM_KMOD_LUSTRE_LDISKFS"
            ;;
        lustre)
            printf '%s\n' "$RPM_LUSTRE"
            ;;
        lustre-osd-ldiskfs-mount)
            printf '%s\n' "$RPM_LUSTRE_LDISKFS_MOUNT"
            ;;
        *)
            die "Internal error: unsupported package name: $package"
            ;;
    esac
}

locate_custom_rpms() {
    local rpm_file metadata name version release arch package expected_filename
    local preferred_rpmbuild preferred_flat
    local -a matches=()

    log "Locating custom Lustre RPMs under ${RPM_DIR}..."

    for package in "${RUNTIME_PACKAGES[@]}"; do
        matches=()
        expected_filename="${package}-${LUSTRE_VERSION}-${CUSTOM_RELEASE}.x86_64.rpm"
        preferred_rpmbuild="${RPM_DIR}/RPMS/x86_64/${expected_filename}"
        preferred_flat="${RPM_DIR}/${expected_filename}"

        if [[ -f "$preferred_rpmbuild" ]]; then
            rpm_file="$preferred_rpmbuild"
        elif [[ -f "$preferred_flat" ]]; then
            rpm_file="$preferred_flat"
        else
            while IFS= read -r -d '' rpm_file; do
                matches+=("$rpm_file")
            done < <(
                find "$RPM_DIR" -maxdepth 5 -type f \
                    -name "$expected_filename" -print0
            )

            ((${#matches[@]} > 0)) || die \
                "Missing ${expected_filename} under ${RPM_DIR}"

            if ((${#matches[@]} > 1)); then
                warn "Multiple copies of ${expected_filename} found; using ${matches[0]}"
            fi
            rpm_file="${matches[0]}"
        fi

        metadata="$(rpm -qp --qf \
            '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}\n' \
            "$rpm_file" 2>/dev/null || true)"
        IFS='|' read -r name version release arch <<<"$metadata"
        [[ "$name" == "$package" &&
           "$version" == "$LUSTRE_VERSION" &&
           "$release" == "$CUSTOM_RELEASE" &&
           "$arch" == "x86_64" ]] || die \
            "Unexpected RPM metadata in ${rpm_file}: ${metadata:-unreadable}"

        set_rpm_path "$package" "$rpm_file"
        log "  ${package}: ${rpm_file}"
    done
}

verify_custom_rpms() {
    local kmod_rpm
    local ldiskfs_rpm
    local package rpm_file

    kmod_rpm="$(get_rpm_path kmod-lustre)"
    ldiskfs_rpm="$(get_rpm_path kmod-lustre-osd-ldiskfs)"

    log "Verifying RPM payloads..."

    rpm -qlp "$kmod_rpm" |
        grep -Eq "/${TARGET_KERNEL}/.*/ko2iblnd\\.ko$" || die \
        "kmod-lustre does not contain ko2iblnd.ko for ${TARGET_KERNEL}"

    rpm -qlp "$kmod_rpm" |
        grep -Eq "/${TARGET_KERNEL}/.*/lustre\\.ko$" || die \
        "kmod-lustre does not contain lustre.ko for ${TARGET_KERNEL}"

    rpm -qlp "$ldiskfs_rpm" |
        grep -Eq "/${TARGET_KERNEL}/.*/osd_ldiskfs\\.ko$" || die \
        "kmod-lustre-osd-ldiskfs does not contain osd_ldiskfs.ko for ${TARGET_KERNEL}"

    for package in "${RUNTIME_PACKAGES[@]}"; do
        rpm_file="$(get_rpm_path "$package")"
        rpm -K "$rpm_file" >/dev/null || die "RPM integrity check failed: $rpm_file"
    done

    if [[ -f "$RPM_DIR/SHA256SUMS" ]]; then
        log "Verifying SHA256SUMS..."
        (
            cd "$RPM_DIR"
            sha256sum --check --ignore-missing SHA256SUMS
        )
    fi
}

check_no_lustre_mounts() {
    local mounts
    mounts="$(findmnt -rn -t lustre -o SOURCE,TARGET 2>/dev/null || true)"

    if [[ -n "$mounts" ]]; then
        printf '%s\n' "$mounts" >&2
        die "Lustre filesystems or targets are mounted. Unmount them before replacing packages."
    fi
}

record_current_state() {
    local state_file="/var/tmp/lustre-pvrdma-install-before-$(date +%Y%m%d-%H%M%S).txt"

    {
        printf 'Date: %s\n' "$(date -Is)"
        printf 'Host: %s\n' "$(hostname)"
        printf 'Kernel: %s\n' "$(uname -r)"
        printf '\nInstalled packages:\n'
        rpm -qa | grep -E '^(kmod-lustre|lustre)-' | sort || true
        printf '\nLoaded modules:\n'
        lsmod | grep -E '^(lustre|lnet|libcfs|ko2iblnd|ksocklnd|osd_ldiskfs)[[:space:]]' ||
            true
        printf '\nRDMA links:\n'
        rdma link show 2>/dev/null || true
        printf '\nLNet NIDs:\n'
        lctl list_nids 2>/dev/null || true
    } > "$state_file"

    log "Saved pre-install state: ${state_file}"
}

lustre_modules_loaded() {
    local module

    for module in "${LUSTRE_MODULES[@]}"; do
        [[ -d "/sys/module/${module}" ]] && return 0
    done
    return 1
}

unload_lustre_modules() {
    (( INSTALL_ONLY == 0 )) || return 0
    lustre_modules_loaded || return 0

    require_command lustre_rmmod
    log "Stopping LNet and unloading currently loaded Lustre modules..."

    lctl network down >/dev/null 2>&1 || true
    lustre_rmmod

    if lustre_modules_loaded; then
        lsmod | grep -E \
            '^(lustre|lnet|libcfs|ko2iblnd|ksocklnd|osd_ldiskfs|obdclass|ptlrpc)[[:space:]]' \
            >&2 || true
        die "Some Lustre/LNet modules are still loaded."
    fi
}

install_runtime_rpms() {
    local -a rpm_files=()
    local package

    for package in "${RUNTIME_PACKAGES[@]}"; do
        rpm_files+=("$(get_rpm_path "$package")")
    done

    log "Installing custom Lustre runtime packages..."
    dnf install -y \
        --setopt=install_weak_deps=False \
        "${rpm_files[@]}"

    log "Refreshing module dependency metadata..."
    depmod -a "$TARGET_KERNEL"

    for package in "${RUNTIME_PACKAGES[@]}"; do
        rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' "$package"
        rpm -q --qf '%{VERSION}-%{RELEASE}\n' "$package" |
            grep -Fxq "${LUSTRE_VERSION}-${CUSTOM_RELEASE}" || die \
            "Unexpected installed version for ${package}"
    done
}

check_secure_boot() {
    (( INSTALL_ONLY == 0 )) || return 0

    if command -v mokutil >/dev/null 2>&1 &&
       mokutil --sb-state 2>/dev/null | grep -qi enabled; then
        die "Secure Boot is enabled. Use --install-only or sign the custom modules."
    fi
}

wait_for_pvrdma_active() {
    local attempt links

    for ((attempt = 1; attempt <= 20; attempt++)); do
        links="$(rdma link show 2>/dev/null || true)"
        if awk -v iface="$IFACE" '
            $0 ~ ("state ACTIVE") && $0 ~ ("netdev " iface "([[:space:]]|$)") {
                found=1
            }
            END { exit !found }
        ' <<<"$links"; then
            printf '%s\n' "$links"
            return 0
        fi
        sleep 1
    done

    rdma link show 2>/dev/null >&2 || true
    return 1
}

reload_and_verify_modules() {
    local ko2iblnd_path package_owner nids

    (( INSTALL_ONLY == 0 )) || {
        warn "RPMs installed without reloading modules. Reboot or reload them before testing."
        return 0
    }

    require_command rdma
    require_command modprobe
    require_command modinfo

    log "Reloading VMware PVRDMA..."
    modprobe -r vmw_pvrdma 2>/dev/null || true
    modprobe vmw_pvrdma

    log "Waiting for PVRDMA to become ACTIVE on ${IFACE}..."
    wait_for_pvrdma_active || die \
        "PVRDMA did not become ACTIVE on ${IFACE} after the driver reload."

    log "Loading the custom Lustre modules..."
    modprobe lnet
    modprobe lustre
    modprobe osd_ldiskfs

    ko2iblnd_path="$(modinfo -n ko2iblnd)"
    package_owner="$(rpm -qf "$ko2iblnd_path")"
    [[ "$package_owner" == \
       "kmod-lustre-${LUSTRE_VERSION}-${CUSTOM_RELEASE}.x86_64" ]] || die \
        "ko2iblnd.ko is owned by an unexpected package: ${package_owner}"

    nids="$(lctl list_nids 2>/dev/null || true)"
    if grep -Eq '@o2ib[0-9]*$' <<<"$nids"; then
        log "Active LNet NID(s):"
        printf '%s\n' "$nids"
    else
        warn "Custom modules loaded, but no o2ib NID is active."
        warn "Check /etc/modprobe.d/lnet.conf and run the deployment script."
    fi

    log "Loaded custom ko2iblnd module: ${ko2iblnd_path}"
}

show_summary() {
    cat <<EOF_SUMMARY

========== Lustre PVRDMA installation summary ==========
Installed release: ${LUSTRE_VERSION}-${CUSTOM_RELEASE}
Target kernel:     ${TARGET_KERNEL}
Running kernel:    $(uname -r)
Interface:         ${IFACE}
Mode:              $([[ "$INSTALL_ONLY" -eq 1 ]] && printf 'install-only' || printf 'install-and-reload')

Installed packages:
$(for package in "${RUNTIME_PACKAGES[@]}"; do
    rpm -q "$package"
done)

RDMA links:
$(rdma link show 2>/dev/null || true)

LNet NIDs:
$(lctl list_nids 2>/dev/null || true)
========================================================
EOF_SUMMARY
}

main() {
    parse_args "$@"
    require_root
    require_command rpm
    require_command dnf
    require_command findmnt
    require_command depmod
    require_command sha256sum
    check_os
    validate_inputs
    locate_custom_rpms
    verify_custom_rpms
    check_no_lustre_mounts
    check_secure_boot
    record_current_state
    unload_lustre_modules
    install_runtime_rpms
    reload_and_verify_modules
    show_summary
}

main "$@"
