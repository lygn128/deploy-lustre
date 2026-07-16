#!/usr/bin/env bash
# Deploy Lustre 2.15.8 on supported Enterprise Linux 8.10 after software installation.
#
# This script configures LNet and deploys one of these roles:
#   mgsmdt - combined MGS + MDT0000 using ldiskfs
#   oss    - one OSS/OST target using ldiskfs
#   client - mount a Lustre filesystem
#
# It performs no DNF/YUM installation and configures no repositories.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
readonly LUSTRE_VERSION="2.15.8"
readonly SERVER_UNAME="4.18.0-553.82.1.el8_lustre.x86_64"
readonly WIPE_TOKEN="YES-I-UNDERSTAND-DATA-WILL-BE-LOST"

DISTRO_ID=""
DISTRO_VERSION=""
DISTRO_NAME=""

ROLE=""
IFACE=""
NETWORK="tcp"
LNET_NETWORK="tcp"
DEVICE=""
FSNAME="fs0"
INDEX="0"
MGS_NID=""
MOUNTPOINT=""
WIPE_CONFIRM=""
OPEN_FIREWALL=0
WRITE_FSTAB=1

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
  sudo ./${SCRIPT_NAME} --role mgsmdt --iface IFACE --device DEVICE [options]
  sudo ./${SCRIPT_NAME} --role oss    --iface IFACE --device DEVICE --mgs-nid NID [options]
  sudo ./${SCRIPT_NAME} --role client --iface IFACE --mgs-nid NID [options]

Required by role:
  mgsmdt:
    --iface IFACE              Network interface used by LNet, for example ens192
    --device DEVICE            MDT block device; /dev/disk/by-id/... is preferred

  oss:
    --iface IFACE              Network interface used by LNet
    --device DEVICE            OST block device
    --mgs-nid NID              MGS NID, for example 192.168.50.11@tcp or
                               192.168.50.11@o2ib for --network rdma

  client:
    --iface IFACE              Network interface used by LNet
    --mgs-nid NID              MGS NID

Options:
  --network tcp|rdma           LNet transport, default tcp. RDMA uses Lustre's
                               o2ib LND and requires a working RDMA interface.
  --fsname NAME                Filesystem name, default fs0; maximum 8 characters
  --index N                    MDT/OST index, default 0
  --mountpoint PATH            Defaults:
                                 mgsmdt: /mnt/FSNAME-mdtINDEX
                                 oss:    /mnt/FSNAME-ostINDEX
                                 client: /mnt/FSNAME
  --wipe-confirm TOKEN         Required only when a new MDT/OST must be formatted.
                               Exact token: ${WIPE_TOKEN}
  --open-firewall              Open TCP port 988 in firewalld
  --no-fstab                   Do not add a persistent mount to /etc/fstab
  -h, --help                   Show this help

Examples:
  sudo ./${SCRIPT_NAME} \\
    --role mgsmdt --iface ens192 \\
    --device /dev/disk/by-id/wwn-REPLACE_ME \\
    --fsname fs0 \\
    --wipe-confirm ${WIPE_TOKEN}

  sudo ./${SCRIPT_NAME} \\
    --role mgsmdt --iface ens34f0 --network rdma \\
    --device /dev/disk/by-id/wwn-REPLACE_ME \\
    --fsname fs0 \\
    --wipe-confirm ${WIPE_TOKEN}

  sudo ./${SCRIPT_NAME} \\
    --role oss --iface ens192 \\
    --device /dev/disk/by-id/wwn-REPLACE_ME \\
    --mgs-nid 192.168.50.11@tcp \\
    --fsname fs0 --index 0 \\
    --wipe-confirm ${WIPE_TOKEN}

  sudo ./${SCRIPT_NAME} \\
    --role client --iface ens192 \\
    --mgs-nid 192.168.50.11@tcp \\
    --fsname fs0 --mountpoint /mnt/fs0

This script never installs RPM packages. Run the software-installation script first.
EOF_USAGE
}

parse_args() {
    while (($#)); do
        case "$1" in
            --role)          [[ $# -ge 2 ]] || die "--role requires a value"; ROLE="$2"; shift 2 ;;
            --iface)         [[ $# -ge 2 ]] || die "--iface requires a value"; IFACE="$2"; shift 2 ;;
            --network)       [[ $# -ge 2 ]] || die "--network requires a value"; NETWORK="$2"; shift 2 ;;
            --device)        [[ $# -ge 2 ]] || die "--device requires a value"; DEVICE="$2"; shift 2 ;;
            --fsname)        [[ $# -ge 2 ]] || die "--fsname requires a value"; FSNAME="$2"; shift 2 ;;
            --index)         [[ $# -ge 2 ]] || die "--index requires a value"; INDEX="$2"; shift 2 ;;
            --mgs-nid)       [[ $# -ge 2 ]] || die "--mgs-nid requires a value"; MGS_NID="$2"; shift 2 ;;
            --mountpoint)    [[ $# -ge 2 ]] || die "--mountpoint requires a value"; MOUNTPOINT="$2"; shift 2 ;;
            --wipe-confirm)  [[ $# -ge 2 ]] || die "--wipe-confirm requires a value"; WIPE_CONFIRM="$2"; shift 2 ;;
            --open-firewall) OPEN_FIREWALL=1; shift ;;
            --no-fstab)      WRITE_FSTAB=0; shift ;;
            -h|--help)       usage; exit 0 ;;
            *)               die "Unknown argument: $1" ;;
        esac
    done
}

require_root() {
    [[ ${EUID} -eq 0 ]] || die "Run this script as root or with sudo."
}

validate_inputs() {
    [[ "$ROLE" =~ ^(mgsmdt|oss|client)$ ]] || die "--role must be mgsmdt, oss, or client"
    [[ -n "$IFACE" ]] || die "--iface is required"
    [[ -d "/sys/class/net/${IFACE}" ]] || die "Network interface does not exist: ${IFACE}"
    case "$NETWORK" in
        tcp)  LNET_NETWORK="tcp" ;;
        rdma) LNET_NETWORK="o2ib" ;;
        *)    die "--network must be tcp or rdma" ;;
    esac
    [[ "$FSNAME" =~ ^[A-Za-z0-9_-]{1,8}$ ]] || die "--fsname must be 1-8 characters: letters, digits, _ or -"
    [[ "$INDEX" =~ ^[0-9]+$ ]] || die "--index must be a non-negative integer"
    (( INDEX <= 65535 )) || die "--index is too large"

    case "$ROLE" in
        mgsmdt)
            [[ -n "$DEVICE" ]] || die "--device is required for mgsmdt"
            [[ "$INDEX" == "0" ]] || die "The combined MGS/MDT mode in this script requires --index 0"
            [[ -n "$MOUNTPOINT" ]] || MOUNTPOINT="/mnt/${FSNAME}-mdt${INDEX}"
            ;;
        oss)
            [[ -n "$DEVICE" ]] || die "--device is required for oss"
            validate_nid
            [[ -n "$MOUNTPOINT" ]] || MOUNTPOINT="/mnt/${FSNAME}-ost${INDEX}"
            ;;
        client)
            [[ -z "$DEVICE" ]] || die "--device is not used for the client role"
            validate_nid
            [[ -n "$MOUNTPOINT" ]] || MOUNTPOINT="/mnt/${FSNAME}"
            ;;
    esac
}

validate_nid() {
    [[ -n "$MGS_NID" ]] || die "--mgs-nid is required for ${ROLE}"
    case "$NETWORK" in
        tcp)
            [[ "$MGS_NID" =~ @tcp[0-9]*$ ]] || die \
                "--mgs-nid must use the TCP LNet selected by --network tcp, for example 192.168.50.11@tcp"
            ;;
        rdma)
            [[ "$MGS_NID" =~ @o2ib[0-9]*$ ]] || die \
                "--mgs-nid must use the o2ib LNet selected by --network rdma, for example 192.168.50.11@o2ib"
            ;;
    esac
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
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1. Run the software-installation script first."
}

check_software_installed() {
    require_command lctl
    require_command lnetctl
    require_command modprobe

    if [[ "$ROLE" == "client" ]]; then
        require_command lfs
        modinfo lustre >/dev/null 2>&1 || die "The Lustre client kernel module is unavailable for $(uname -r)."
    else
        require_command mkfs.lustre
        require_command tunefs.lustre
        require_command wipefs
        [[ "$(uname -r)" == "$SERVER_UNAME" ]] || die \
            "Server deployment requires running kernel ${SERVER_UNAME}; current kernel is $(uname -r). Reboot into the Whamcloud kernel first."
        modinfo lustre >/dev/null 2>&1 || die "The Lustre server module is unavailable for $(uname -r)."
        modinfo osd_ldiskfs >/dev/null 2>&1 || die "The osd_ldiskfs module is unavailable for $(uname -r)."
    fi

    if [[ "$NETWORK" == "rdma" ]]; then
        modinfo ko2iblnd >/dev/null 2>&1 || die \
            "The Lustre RDMA module ko2iblnd is unavailable for $(uname -r). Install an RDMA-enabled Lustre module package first."
    fi
}

secure_boot_check() {
    if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
        die "Secure Boot is enabled. Disable it or sign the Lustre modules before deployment."
    fi
}

configure_firewall() {
    if [[ "$NETWORK" == "rdma" ]]; then
        (( OPEN_FIREWALL )) && warn \
            "--open-firewall only manages Lustre TCP port 988 and is ignored for --network rdma."
        return 0
    fi

    if ! systemctl is-active --quiet firewalld; then
        return 0
    fi

    if (( OPEN_FIREWALL )); then
        require_command firewall-cmd
        log "Opening Lustre TCP port 988 in firewalld..."
        firewall-cmd --permanent --add-port=988/tcp
        firewall-cmd --reload
    else
        warn "firewalld is active. Ensure TCP/988 is allowed between Lustre nodes, or rerun with --open-firewall."
    fi
}

configure_lnet() {
    local lnet_config="${LNET_NETWORK}(${IFACE})"
    log "Configuring LNet ${NETWORK} transport as ${lnet_config}..."
    cat > /etc/modprobe.d/lnet.conf <<EOF_LNET
# Managed by ${SCRIPT_NAME}
options lnet networks="${lnet_config}"
EOF_LNET

    if [[ "$ROLE" == "client" ]]; then
        cat > /etc/modules-load.d/lustre.conf <<'EOF_MODULES'
lnet
lustre
EOF_MODULES
    else
        cat > /etc/modules-load.d/lustre.conf <<'EOF_MODULES'
lnet
lustre
osd_ldiskfs
EOF_MODULES
    fi

    if findmnt -rn -t lustre | grep -q .; then
        warn "A Lustre filesystem is already mounted; preserving currently loaded modules."
    else
        local module
        for module in osd_ldiskfs lustre ko2iblnd ksocklnd lnet; do
            modprobe -r "$module" 2>/dev/null || true
        done
    fi

    modprobe lnet
    modprobe lustre
    [[ "$ROLE" == "client" ]] || modprobe osd_ldiskfs

    local nids active_network
    nids="$(lctl list_nids 2>/dev/null || true)"
    if ! grep -Eq "@${LNET_NETWORK}(0)?$" <<<"$nids"; then
        die "LNet did not create an ${LNET_NETWORK} NID. Check interface ${IFACE}, the ${NETWORK} transport, and the kernel log."
    fi

    active_network="$(lnetctl net show --net "$LNET_NETWORK" 2>/dev/null || true)"
    if ! awk -v iface="$IFACE" \
        '$1 ~ /^[0-9]+:$/ && $2 == iface { found=1 } END { exit !found }' <<<"$active_network"; then
        die "LNet ${LNET_NETWORK} is not active on interface ${IFACE}. Check the interface state and the kernel log."
    fi

    log "Local NID(s):"
    lctl list_nids
    printf '%s\n' "$active_network"
}

check_device_safe_to_format() {
    [[ -b "$DEVICE" ]] || die "Not a block device: ${DEVICE}"

    local resolved
    resolved="$(readlink -f "$DEVICE")"
    [[ -b "$resolved" ]] || die "Unable to resolve block device: ${DEVICE}"

    if lsblk -nrpo NAME,MOUNTPOINT "$resolved" | awk '$2 != "" {found=1} END {exit !found}'; then
        lsblk -nrpo NAME,SIZE,FSTYPE,MOUNTPOINT "$resolved" >&2
        die "The target device or one of its children is mounted. Unmount it first."
    fi

    local device_tree swapdev
    device_tree="$(lsblk -nrpo NAME "$resolved")"
    while IFS= read -r swapdev; do
        [[ -n "$swapdev" ]] || continue
        swapdev="$(readlink -f "$swapdev")"
        if grep -Fxq "$swapdev" <<<"$device_tree"; then
            die "The target device or one of its children is active swap: ${swapdev}"
        fi
    done < <(swapon --noheadings --raw --show=NAME 2>/dev/null || true)

    local root_source root_ancestors target_name
    root_source="$(findmnt -n -o SOURCE /)"
    root_ancestors="$(lsblk -s -n -o NAME "$root_source" 2>/dev/null || true)"
    target_name="$(basename "$resolved")"
    if grep -Fxq "$target_name" <<<"$root_ancestors"; then
        die "Refusing to format a device in the root filesystem storage chain: ${resolved}"
    fi

    [[ "$WIPE_CONFIRM" == "$WIPE_TOKEN" ]] || die \
        "Formatting is disabled. Re-run with: --wipe-confirm ${WIPE_TOKEN}"

    warn "ABOUT TO DESTROY ALL DATA ON: ${DEVICE} -> ${resolved}"
    lsblk -o NAME,MODEL,SERIAL,SIZE,TYPE,FSTYPE,MOUNTPOINT "$resolved"
    sleep 3
}

stable_device_path() {
    local resolved=$1
    local candidate=""
    candidate="$(find -L /dev/disk/by-id -maxdepth 1 -type l -samefile "$resolved" 2>/dev/null | sort | head -n1 || true)"

    if [[ -n "$candidate" ]]; then
        printf '%s\n' "$candidate"
    else
        printf '%s\n' "$resolved"
    fi
}

fstab_add_once() {
    local source=$1 mountpoint=$2 fstype=$3 options=$4
    local tmp
    tmp="$(mktemp /etc/fstab.XXXXXX)"
    cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
    awk -v mp="$mountpoint" 'NF < 2 || $2 != mp' /etc/fstab > "$tmp"
    printf '%s %s %s %s 0 0\n' "$source" "$mountpoint" "$fstype" "$options" >> "$tmp"
    chmod --reference=/etc/fstab "$tmp"
    chown --reference=/etc/fstab "$tmp"
    mv -f "$tmp" /etc/fstab
}

existing_target_matches() {
    local kind=$1 resolved=$2
    local type info hex expected
    type="$(blkid -o value -s TYPE "$resolved" 2>/dev/null || true)"
    [[ "$type" == "lustre" ]] || return 1

    info="$(tunefs.lustre --dryrun "$resolved" 2>&1 || true)"
    printf -v hex '%04X' "$INDEX"
    case "$kind" in
        mdt) expected="${FSNAME}-MDT${hex}" ;;
        ost) expected="${FSNAME}-OST${hex}" ;;
        *) return 1 ;;
    esac

    if grep -qiE "Target:[[:space:]]*${expected}([[:space:]]|$)" <<<"$info"; then
        log "Existing matching Lustre target detected: ${expected}; formatting will be skipped."
        return 0
    fi

    warn "The device already contains a Lustre target, but it is not ${expected}:"
    printf '%s\n' "$info" >&2
    die "Refusing to overwrite an existing non-matching Lustre target."
}

mount_existing_server_target() {
    local resolved=$1
    local stable
    mkdir -p "$MOUNTPOINT"
    if mountpoint -q "$MOUNTPOINT"; then
        log "Already mounted: ${MOUNTPOINT}"
    else
        mount -t lustre "$resolved" "$MOUNTPOINT"
    fi
    if (( WRITE_FSTAB )); then
        stable="$(stable_device_path "$resolved")"
        fstab_add_once "$stable" "$MOUNTPOINT" lustre 'defaults,_netdev,nofail,x-systemd.requires=network-online.target'
    fi
    tunefs.lustre --dryrun "$resolved" || true
    lctl dl
}

format_and_mount_mgsmdt() {
    local resolved stable
    resolved="$(readlink -f "$DEVICE")"
    [[ -b "$resolved" ]] || die "Not a block device: ${DEVICE}"

    if existing_target_matches mdt "$resolved"; then
        mount_existing_server_target "$resolved"
        return 0
    fi

    check_device_safe_to_format
    log "Clearing old signatures on ${resolved}..."
    wipefs -a "$resolved"

    log "Creating combined MGS + MDT index ${INDEX} for filesystem ${FSNAME}..."
    mkfs.lustre \
        --mgs \
        --mdt \
        --fsname="$FSNAME" \
        --index="$INDEX" \
        --backfstype=ldiskfs \
        "$resolved"

    mkdir -p "$MOUNTPOINT"
    mount -t lustre "$resolved" "$MOUNTPOINT"

    if (( WRITE_FSTAB )); then
        stable="$(stable_device_path "$resolved")"
        fstab_add_once "$stable" "$MOUNTPOINT" lustre 'defaults,_netdev,nofail,x-systemd.requires=network-online.target'
    fi

    log "MGS/MDT mounted at ${MOUNTPOINT}"
    tunefs.lustre --dryrun "$resolved" || true
    lctl dl
}

format_and_mount_ost() {
    local resolved stable
    resolved="$(readlink -f "$DEVICE")"
    [[ -b "$resolved" ]] || die "Not a block device: ${DEVICE}"

    log "Testing LNet connectivity to ${MGS_NID}..."
    lnetctl ping "$MGS_NID"

    if existing_target_matches ost "$resolved"; then
        mount_existing_server_target "$resolved"
        return 0
    fi

    check_device_safe_to_format
    log "Clearing old signatures on ${resolved}..."
    wipefs -a "$resolved"

    log "Creating OST index ${INDEX} for filesystem ${FSNAME}..."
    mkfs.lustre \
        --ost \
        --fsname="$FSNAME" \
        --index="$INDEX" \
        --mgsnode="$MGS_NID" \
        --backfstype=ldiskfs \
        "$resolved"

    mkdir -p "$MOUNTPOINT"
    mount -t lustre "$resolved" "$MOUNTPOINT"

    if (( WRITE_FSTAB )); then
        stable="$(stable_device_path "$resolved")"
        fstab_add_once "$stable" "$MOUNTPOINT" lustre 'defaults,_netdev,nofail,x-systemd.requires=network-online.target'
    fi

    log "OST mounted at ${MOUNTPOINT}"
    tunefs.lustre --dryrun "$resolved" || true
    lctl dl
}

mount_client() {
    log "Testing LNet connectivity to ${MGS_NID}..."
    lnetctl ping "$MGS_NID"

    mkdir -p "$MOUNTPOINT"
    local source="${MGS_NID}:/${FSNAME}"

    if mountpoint -q "$MOUNTPOINT"; then
        local mounted_source
        mounted_source="$(findmnt -n -o SOURCE --target "$MOUNTPOINT" || true)"
        [[ "$mounted_source" == "$source" ]] || die \
            "${MOUNTPOINT} is already mounted from ${mounted_source}, not ${source}."
        log "Already mounted: ${MOUNTPOINT}"
    else
        mount -t lustre "$source" "$MOUNTPOINT"
    fi

    if (( WRITE_FSTAB )); then
        fstab_add_once "$source" "$MOUNTPOINT" lustre 'defaults,_netdev,nofail,x-systemd.requires=network-online.target'
    fi

    log "Client mounted ${source} at ${MOUNTPOINT}"
    lfs df -h "$MOUNTPOINT" || true
}

print_summary() {
    cat <<EOF_SUMMARY

========== Lustre deployment summary ==========
Role:           ${ROLE}
LNet transport: ${NETWORK} (${LNET_NETWORK})
EL release:     ${DISTRO_NAME}
Running kernel: $(uname -r)
Local NID(s):
$(lctl list_nids 2>/dev/null || true)
Lustre mounts:
$(findmnt -t lustre 2>/dev/null || true)
===============================================
EOF_SUMMARY
}

main() {
    parse_args "$@"
    require_root
    validate_inputs
    check_os
    check_software_installed
    secure_boot_check
    configure_firewall
    configure_lnet

    case "$ROLE" in
        mgsmdt) format_and_mount_mgsmdt ;;
        oss)    format_and_mount_ost ;;
        client) mount_client ;;
    esac

    print_summary
}

main "$@"
