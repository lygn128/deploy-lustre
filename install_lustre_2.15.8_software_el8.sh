#!/usr/bin/env bash
# Install Lustre 2.15.8 software on supported Enterprise Linux 8.10 systems.
#
# This script ONLY installs repositories, kernels and RPM packages.
# It does NOT configure LNet, format disks, create MDT/OST targets,
# mount filesystems, or modify /etc/fstab.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
readonly LUSTRE_VERSION="2.15.8"
readonly SERVER_KREL="4.18.0-553.82.1.el8_lustre"
readonly SERVER_UNAME="${SERVER_KREL}.x86_64"
readonly TESTED_CLIENT_UNAME="4.18.0-553.82.1.el8_10.x86_64"
readonly REPO_FILE="/etc/yum.repos.d/whamcloud-lustre-${LUSTRE_VERSION}.repo"

DISTRO_ID=""
DISTRO_VERSION=""
DISTRO_NAME=""

ROLE=""
CLIENT_MODE="dkms"
AUTO_REBOOT=0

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
  sudo ./${SCRIPT_NAME} --role server [--auto-reboot]
  sudo ./${SCRIPT_NAME} --role client [--client-mode dkms|kmod]

Roles:
  server                 Install the MGS/MDS/OSS software stack:
                         Whamcloud patched kernel, e2fsprogs-wc,
                         Lustre server and ldiskfs modules.

  client                 Install Lustre client software only.

Options:
  --client-mode dkms     Build the client module for the running EL8 kernel.
                         This is the default and is convenient for test clients.

  --client-mode kmod     Install the prebuilt client kmod. The running kernel
                         must be exactly ${TESTED_CLIENT_UNAME}.

  --auto-reboot          For the server role, reboot automatically when the
                         patched kernel has been installed but is not running.

  -h, --help             Show this help.

Examples:
  sudo ./${SCRIPT_NAME} --role server
  sudo reboot
  # After reboot, run the separate deployment script.

  sudo ./${SCRIPT_NAME} --role client --client-mode dkms
  # Then run the separate deployment script.

This script never touches data disks and never runs mkfs.lustre.
EOF_USAGE
}

parse_args() {
    while (($#)); do
        case "$1" in
            --role)        [[ $# -ge 2 ]] || die "--role requires a value"; ROLE="$2"; shift 2 ;;
            --client-mode) [[ $# -ge 2 ]] || die "--client-mode requires a value"; CLIENT_MODE="$2"; shift 2 ;;
            --auto-reboot) AUTO_REBOOT=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "Unknown argument: $1" ;;
        esac
    done
}

require_root() {
    [[ ${EUID} -eq 0 ]] || die "Run this script as root or with sudo."
}

validate_inputs() {
    [[ "$ROLE" =~ ^(server|client)$ ]] || die "--role must be server or client"
    [[ "$CLIENT_MODE" =~ ^(dkms|kmod)$ ]] || die "--client-mode must be dkms or kmod"
    if [[ "$ROLE" == "server" && "$CLIENT_MODE" != "dkms" ]]; then
        warn "--client-mode is ignored for the server role."
    fi
}

check_os() {
    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    # shellcheck disable=SC1091
    source /etc/os-release

    DISTRO_ID="${ID:-unknown}"
    DISTRO_VERSION="${VERSION_ID:-unknown}"
    DISTRO_NAME="${PRETTY_NAME:-${NAME:-Enterprise Linux}}"

    case "$DISTRO_ID" in
        rocky|rhel|almalinux|ol) ;;
        *) die "Supported systems are Rocky, RHEL, AlmaLinux, or Oracle Linux 8.10; detected ID=${DISTRO_ID}" ;;
    esac

    [[ "$DISTRO_VERSION" == "8.10" ]] || die \
        "Enterprise Linux 8.10 is required; detected ${DISTRO_NAME} VERSION_ID=${DISTRO_VERSION}"
    [[ "$(uname -m)" == "x86_64" ]] || die "Only x86_64 is supported by this script"

    if [[ "$DISTRO_ID" == "rhel" ]]; then
        command -v subscription-manager >/dev/null 2>&1 || die \
            "subscription-manager is missing. Install/register RHEL before running this script."
        subscription-manager identity >/dev/null 2>&1 || die \
            "RHEL is not registered. Run: subscription-manager register"
    fi
}

enable_builder_repo() {
    case "$DISTRO_ID" in
        rhel)
            log "Enabling RHEL 8 CodeReady Builder..."
            subscription-manager repos \
                --enable=codeready-builder-for-rhel-8-x86_64-rpms >/dev/null
            ;;
        rocky|almalinux)
            if dnf repolist all 2>/dev/null | awk '{print $1}' | grep -qx 'powertools'; then
                dnf config-manager --set-enabled powertools
            elif dnf repolist all 2>/dev/null | awk '{print $1}' | grep -qx 'crb'; then
                dnf config-manager --set-enabled crb
            else
                warn "Neither powertools nor crb was found. Some dependencies may be unavailable."
            fi
            ;;
        ol)
            if dnf repolist all 2>/dev/null | awk '{print $1}' | grep -qx 'ol8_codeready_builder'; then
                dnf config-manager --set-enabled ol8_codeready_builder
            else
                warn "Oracle Linux repository ol8_codeready_builder was not found."
            fi
            ;;
    esac
}

install_epel() {
    if rpm -q epel-release >/dev/null 2>&1; then
        return 0
    fi

    if dnf -q list --available epel-release >/dev/null 2>&1; then
        dnf install -y epel-release
    else
        dnf install -y \
            https://dl.fedoraproject.org/pub/epel/epel-release-latest-8.noarch.rpm
    fi
}

configure_repos() {
    log "Installing base package-management tools..."
    dnf install -y dnf-plugins-core ca-certificates curl grubby chrony kmod mokutil
    enable_builder_repo
    systemctl enable --now chronyd

    cat > "$REPO_FILE" <<'EOF_REPO'
[lustre-2.15.8-server]
name=Whamcloud Lustre 2.15.8 Server EL8.10
baseurl=https://downloads.whamcloud.com/public/lustre/lustre-2.15.8/el8.10/server/
enabled=0
gpgcheck=0
sslverify=1

[lustre-2.15.8-client]
name=Whamcloud Lustre 2.15.8 Client EL8.10
baseurl=https://downloads.whamcloud.com/public/lustre/lustre-2.15.8/el8.10/client/
enabled=0
gpgcheck=0
sslverify=1

[e2fsprogs-wc-1.47.3]
name=Whamcloud e2fsprogs 1.47.3.wc2 EL8
baseurl=https://downloads.whamcloud.com/public/e2fsprogs/1.47.3.wc2/el8/
enabled=0
gpgcheck=0
sslverify=1
EOF_REPO

    dnf clean metadata
}

check_repo_metadata() {
    local repo_id=$1
    log "Checking repository: ${repo_id}"
    dnf -q makecache --disablerepo='*' --enablerepo="$repo_id"
}

warn_secure_boot() {
    if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
        warn "Secure Boot is enabled. Installation can finish, but unsigned Lustre modules may fail to load during deployment."
    fi
}

install_server() {
    check_repo_metadata lustre-2.15.8-server
    check_repo_metadata e2fsprogs-wc-1.47.3

    log "Installing Whamcloud Lustre server kernel ${SERVER_UNAME}..."
    dnf install -y --enablerepo=lustre-2.15.8-server \
        "kernel-${SERVER_UNAME}" \
        "kernel-core-${SERVER_UNAME}" \
        "kernel-modules-${SERVER_UNAME}" \
        "kernel-modules-extra-${SERVER_UNAME}" \
        "kernel-devel-${SERVER_UNAME}"

    log "Installing Whamcloud e2fsprogs and Lustre ldiskfs server packages..."
    dnf install -y --allowerasing --enablerepo=e2fsprogs-wc-1.47.3 \
        e2fsprogs e2fsprogs-libs libcom_err libss

    dnf install -y --enablerepo=lustre-2.15.8-server \
        kmod-lustre \
        kmod-lustre-osd-ldiskfs \
        lustre \
        lustre-osd-ldiskfs-mount

    depmod -a "$SERVER_UNAME"

    local kernel_image="/boot/vmlinuz-${SERVER_UNAME}"
    [[ -f "$kernel_image" ]] || die "Installed kernel image not found: ${kernel_image}"
    grubby --set-default "$kernel_image"
    log "Default boot kernel: $(grubby --default-kernel)"

    warn_secure_boot

    if [[ "$(uname -r)" != "$SERVER_UNAME" ]]; then
        warn "Software installation is complete, but the running kernel is $(uname -r)."
        warn "Reboot into ${SERVER_UNAME}, then run the separate deployment script."
        if (( AUTO_REBOOT )); then
            log "Rebooting now because --auto-reboot was specified."
            reboot
        fi
        return 0
    fi

    log "The required Lustre server kernel is already running."
}

install_client() {
    check_repo_metadata lustre-2.15.8-client

    case "$CLIENT_MODE" in
        dkms)
            log "Installing Lustre client with DKMS for kernel $(uname -r)..."
            install_epel
            enable_builder_repo
            dnf install -y \
                dkms gcc make elfutils-libelf-devel \
                "kernel-devel-$(uname -r)" kernel-headers
            dnf install -y --enablerepo=lustre-2.15.8-client \
                lustre-client-dkms lustre-client
            dkms autoinstall -k "$(uname -r)"
            ;;
        kmod)
            [[ "$(uname -r)" == "$TESTED_CLIENT_UNAME" ]] || die \
                "kmod mode requires ${TESTED_CLIENT_UNAME}; current kernel is $(uname -r). Use --client-mode dkms or boot the tested kernel."
            log "Installing the prebuilt Lustre client kmod..."
            dnf install -y --enablerepo=lustre-2.15.8-client \
                kmod-lustre-client lustre-client
            ;;
    esac

    depmod -a
    warn_secure_boot
}

print_summary() {
    cat <<EOF_SUMMARY

========== Software installation summary ==========
Role:             ${ROLE}
EL release:       ${DISTRO_NAME}
Running kernel:   $(uname -r)
Default kernel:   $(grubby --default-kernel 2>/dev/null || true)
Installed Lustre packages:
$(rpm -qa | grep -E '^(lustre|kmod-lustre)' | sort || true)

No LNet configuration, disk formatting, target creation, mounting,
or /etc/fstab changes were performed by this script.
===================================================
EOF_SUMMARY
}

main() {
    parse_args "$@"
    require_root
    validate_inputs
    check_os
    configure_repos

    case "$ROLE" in
        server) install_server ;;
        client) install_client ;;
    esac

    print_summary
}

main "$@"
