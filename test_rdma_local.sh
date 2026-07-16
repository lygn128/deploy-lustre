#!/usr/bin/env bash
# Read-only RDMA and Lustre o2ib readiness test for Enterprise Linux 8.
# The default rping self-test uses only local memory and an RDMA CM service port;
# it does not change network, LNet, firewall, module, or storage configuration.

set -uo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"

IFACE="ens34f0"
RDMA_DEVICE_OVERRIDE=""
LOCAL_IP=""
MODE="self"
PEER_IP=""
PORT="17471"
COUNT="5"
TIMEOUT_SECONDS="20"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
TMP_DIR=""
SERVER_PID=""
SERVER_LOG=""
CLIENT_LOG=""
ALLOW_UNMAPPED_PORTS=0
USING_PVRDMA=0

info() { printf '[INFO] %s\n' "$*"; }
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf '[PASS] %s\n' "$*"; }
warn() { WARN_COUNT=$((WARN_COUNT + 1)); printf '[WARN] %s\n' "$*" >&2; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf '[FAIL] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF_USAGE
Usage:
  ./${SCRIPT_NAME} [--iface IFACE] [--local-ip IP]
  ./${SCRIPT_NAME} --iface IFACE --listen [options]
  ./${SCRIPT_NAME} --iface IFACE --peer PEER_IP [options]

Default behavior:
  Inspect the local RDMA device, link, GID, userspace verbs, ko2iblnd, and
  run a same-host rping data-path test. Default interface: ${IFACE}

Modes:
  --self-test              Same-host rping test (default). This does not test
                           the physical cable or switch path.
  --no-rping               Run local inspection only; do not send RDMA traffic.
  --listen                 Start a persistent rping server after local checks.
  --peer PEER_IP           Connect to an rping server on another host. This is
                           the recommended end-to-end fabric test.

Options:
  --iface IFACE            Network interface associated with the RDMA device.
  --rdma-device DEVICE     Explicit verbs device, for example vmw_pvrdma0.
                           Normally detected automatically.
  --local-ip IP            Source/bind IPv4 address. By default the first global
                           IPv4 address on IFACE is used.
  --port N                 rping port, default ${PORT}.
  --count N                Number of messages, default ${COUNT}.
  --timeout N              Client timeout in seconds, default ${TIMEOUT_SECONDS}.
  -h, --help               Show this help.

Two-host example:
  # Host A
  ./${SCRIPT_NAME} --iface ens34f0 --listen

  # Host B
  ./${SCRIPT_NAME} --iface ens34f0 --peer HOST_A_RDMA_IP

Exit status:
  0 = all requested checks passed
  1 = one or more checks failed
  2 = no failures, but one or more checks were incomplete or unavailable
EOF_USAGE
}

need_value() {
    [[ $# -ge 2 ]] || die "$1 requires a value"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --iface)
                need_value "$@"; IFACE="$2"; shift 2
                ;;
            --local-ip)
                need_value "$@"; LOCAL_IP="$2"; shift 2
                ;;
            --rdma-device)
                need_value "$@"; RDMA_DEVICE_OVERRIDE="$2"; shift 2
                ;;
            --self-test)
                MODE="self"; PEER_IP=""; shift
                ;;
            --no-rping)
                MODE="inspect"; PEER_IP=""; shift
                ;;
            --listen)
                MODE="listen"; PEER_IP=""; shift
                ;;
            --peer)
                need_value "$@"; MODE="peer"; PEER_IP="$2"; shift 2
                ;;
            --port)
                need_value "$@"; PORT="$2"; shift 2
                ;;
            --count)
                need_value "$@"; COUNT="$2"; shift 2
                ;;
            --timeout)
                need_value "$@"; TIMEOUT_SECONDS="$2"; shift 2
                ;;
            -h|--help)
                usage; exit 0
                ;;
            *)
                die "Unknown argument: $1"
                ;;
        esac
    done

    [[ -n "$IFACE" ]] || die "--iface cannot be empty"
    [[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || die "--port must be between 1 and 65535"
    [[ "$COUNT" =~ ^[0-9]+$ ]] && (( COUNT >= 1 && COUNT <= 1000000 )) || die "--count must be between 1 and 1000000"
    [[ "$TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] && (( TIMEOUT_SECONDS >= 1 && TIMEOUT_SECONDS <= 300 )) || \
        die "--timeout must be between 1 and 300 seconds"
    [[ "$MODE" != "peer" || -n "$PEER_IP" ]] || die "--peer requires an address"
}

cleanup() {
    if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    [[ -n "$SERVER_LOG" && -f "$SERVER_LOG" ]] && rm -f -- "$SERVER_LOG"
    [[ -n "$CLIENT_LOG" && -f "$CLIENT_LOG" ]] && rm -f -- "$CLIENT_LOG"
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rmdir -- "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

command_check() {
    local command_name=$1 package_hint=$2 required=$3
    if command -v "$command_name" >/dev/null 2>&1; then
        pass "Command available: ${command_name}"
        return 0
    fi

    if [[ "$required" == "required" ]]; then
        fail "Command missing: ${command_name}; install package ${package_hint}"
    else
        warn "Command missing: ${command_name}; install package ${package_hint}"
    fi
    return 1
}

check_interface() {
    info "Checking interface ${IFACE}..."
    if [[ ! -d "/sys/class/net/${IFACE}" ]]; then
        fail "Network interface does not exist: ${IFACE}"
        return 1
    fi
    pass "Network interface exists: ${IFACE}"

    local operstate="unknown" carrier="unknown" driver_path=""
    [[ -r "/sys/class/net/${IFACE}/operstate" ]] && operstate="$(<"/sys/class/net/${IFACE}/operstate")"
    if [[ "$operstate" == "up" ]]; then
        pass "Interface operational state is up"
    else
        fail "Interface operational state is ${operstate}"
    fi

    if [[ -r "/sys/class/net/${IFACE}/carrier" ]]; then
        carrier="$(<"/sys/class/net/${IFACE}/carrier")"
        if [[ "$carrier" == "1" ]]; then
            pass "Interface carrier is present"
        else
            fail "Interface carrier is absent"
        fi
    else
        warn "Interface does not expose a carrier value"
    fi

    driver_path="$(readlink -f "/sys/class/net/${IFACE}/device/driver" 2>/dev/null || true)"
    if [[ -n "$driver_path" ]]; then
        info "Network driver: ${driver_path##*/}"
    else
        warn "Unable to determine the network driver for ${IFACE}"
    fi

    if command -v ip >/dev/null 2>&1; then
        ip -details link show dev "$IFACE" 2>/dev/null || true
    fi
}

select_local_ip() {
    command -v ip >/dev/null 2>&1 || return 1

    local addresses address found=0
    addresses="$(ip -o -4 addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' || true)"
    if [[ -z "$addresses" ]]; then
        fail "No global IPv4 address is configured on ${IFACE}; o2ib and rping need an IP address"
        return 1
    fi

    info "IPv4 address(es) on ${IFACE}: ${addresses//$'\n'/, }"
    if [[ -z "$LOCAL_IP" ]]; then
        LOCAL_IP="${addresses%%/*}"
        LOCAL_IP="${LOCAL_IP%%$'\n'*}"
    else
        while IFS= read -r address; do
            [[ "${address%%/*}" == "$LOCAL_IP" ]] && found=1
        done <<<"$addresses"
        if (( ! found )); then
            fail "--local-ip ${LOCAL_IP} is not assigned to ${IFACE}"
            return 1
        fi
    fi

    pass "Selected local RDMA address: ${LOCAL_IP}"
    return 0
}

RDMA_DEVICES=()

add_rdma_device() {
    local candidate=$1 existing
    [[ -n "$candidate" ]] || return 0
    for existing in "${RDMA_DEVICES[@]:-}"; do
        [[ "$existing" == "$candidate" ]] && return 0
    done
    RDMA_DEVICES+=("$candidate")
}

discover_rdma_devices() {
    local path relative device driver_path driver_name rdma_links mapped_device
    local pvrdma_devices=()

    info "RDMA device inventory:"
    for path in /sys/class/infiniband/*; do
        [[ -d "$path" ]] || continue
        device="${path##*/}"
        driver_path="$(readlink -f "${path}/device/driver" 2>/dev/null || true)"
        driver_name="${driver_path##*/}"
        [[ -n "$driver_name" ]] || driver_name="unknown"
        info "  ${device} (driver=${driver_name})"
        [[ "$driver_name" == "vmw_pvrdma" ]] && pvrdma_devices+=("$device")
    done

    if [[ -n "$RDMA_DEVICE_OVERRIDE" ]]; then
        if [[ ! -d "/sys/class/infiniband/${RDMA_DEVICE_OVERRIDE}" ]]; then
            fail "Requested RDMA device does not exist: ${RDMA_DEVICE_OVERRIDE}"
            return 1
        fi
        add_rdma_device "$RDMA_DEVICE_OVERRIDE"
        ALLOW_UNMAPPED_PORTS=1
        driver_path="$(readlink -f "/sys/class/infiniband/${RDMA_DEVICE_OVERRIDE}/device/driver" 2>/dev/null || true)"
        [[ "${driver_path##*/}" == "vmw_pvrdma" ]] && USING_PVRDMA=1
        pass "Using explicitly selected RDMA device: ${RDMA_DEVICE_OVERRIDE}"
        return 0
    fi

    for path in "/sys/class/net/${IFACE}/device/infiniband/"*; do
        [[ -e "$path" ]] || continue
        add_rdma_device "${path##*/}"
    done

    for path in /sys/class/infiniband/*/device/net/"${IFACE}"; do
        [[ -e "$path" ]] || continue
        relative="${path#/sys/class/infiniband/}"
        add_rdma_device "${relative%%/*}"
    done

    # Some drivers, including virtual RDMA implementations, expose the netdev
    # association only through per-GID ndev metadata.
    for path in /sys/class/infiniband/*/ports/*/gid_attrs/ndevs/*; do
        [[ -r "$path" ]] || continue
        [[ "$(<"$path")" == "$IFACE" ]] || continue
        relative="${path#/sys/class/infiniband/}"
        add_rdma_device "${relative%%/*}"
    done

    # Newer iproute2 versions report the association in `rdma link show` even
    # when there is no direct /sys/class/net/.../infiniband link.
    if command -v rdma >/dev/null 2>&1; then
        rdma_links="$(rdma link show 2>/dev/null || true)"
        while IFS= read -r mapped_device; do
            [[ -n "$mapped_device" ]] && add_rdma_device "$mapped_device"
        done < <(awk -v iface="$IFACE" '
            {
                matched=0
                for (i=1; i<NF; i++)
                    if ($i == "netdev" && $(i+1) == iface) matched=1
                if (matched) {
                    for (i=1; i<NF; i++)
                        if ($i == "link") {
                            split($(i+1), value, "/")
                            print value[1]
                        }
                }
            }' <<<"$rdma_links")
    fi

    # VMware PVRDMA presents a separate vmw_pvrdma verbs device paired with a
    # vmxnet3 protocol interface. Older kernels may expose no direct sysfs link.
    if ((${#RDMA_DEVICES[@]} == 0)) && ((${#pvrdma_devices[@]} == 1)); then
        driver_path="$(readlink -f "/sys/class/net/${IFACE}/device/driver" 2>/dev/null || true)"
        if [[ "${driver_path##*/}" == "vmxnet3" ]]; then
            add_rdma_device "${pvrdma_devices[0]}"
            ALLOW_UNMAPPED_PORTS=1
            USING_PVRDMA=1
            pass "Detected VMware PVRDMA pairing: ${IFACE} (vmxnet3) -> ${pvrdma_devices[0]} (vmw_pvrdma)"
        fi
    fi

    if ((${#RDMA_DEVICES[@]} == 0)); then
        fail "No RDMA device is associated with network interface ${IFACE}"
        if ((${#pvrdma_devices[@]} > 1)); then
            warn "Multiple VMware PVRDMA devices exist; select one with --rdma-device DEVICE"
        elif compgen -G '/sys/class/infiniband/*' >/dev/null; then
            warn "RDMA devices exist but could not be mapped; rerun with --rdma-device DEVICE"
        fi
        return 1
    fi

    for device in "${RDMA_DEVICES[@]}"; do
        driver_path="$(readlink -f "/sys/class/infiniband/${device}/device/driver" 2>/dev/null || true)"
        [[ "${driver_path##*/}" == "vmw_pvrdma" ]] && USING_PVRDMA=1
    done

    pass "RDMA device(s) for ${IFACE}: ${RDMA_DEVICES[*]}"
    return 0
}

port_maps_to_interface() {
    local port_dir=$1 ndev_file ndev found_metadata=0
    (( ALLOW_UNMAPPED_PORTS )) && return 0
    for ndev_file in "${port_dir}/gid_attrs/ndevs/"*; do
        [[ -r "$ndev_file" ]] || continue
        found_metadata=1
        ndev="$(<"$ndev_file")"
        [[ "$ndev" == "$IFACE" ]] && return 0
    done
    (( found_metadata )) && return 1
    return 0
}

check_rdma_ports() {
    local device port_dir port state physical link_layer rate gid_file gid nonzero_gid
    local checked_ports=0

    for device in "${RDMA_DEVICES[@]}"; do
        info "Inspecting RDMA device ${device}..."
        for port_dir in "/sys/class/infiniband/${device}/ports/"*; do
            [[ -d "$port_dir" ]] || continue
            port_maps_to_interface "$port_dir" || continue
            checked_ports=$((checked_ports + 1))
            port="${port_dir##*/}"
            state="unknown"
            physical="unknown"
            link_layer="unknown"
            rate="unknown"
            [[ -r "${port_dir}/state" ]] && state="$(<"${port_dir}/state")"
            [[ -r "${port_dir}/phys_state" ]] && physical="$(<"${port_dir}/phys_state")"
            [[ -r "${port_dir}/link_layer" ]] && link_layer="$(<"${port_dir}/link_layer")"
            [[ -r "${port_dir}/rate" ]] && rate="$(<"${port_dir}/rate")"

            info "${device} port ${port}: state=${state}, physical=${physical}, layer=${link_layer}, rate=${rate}"
            if [[ "$state" == *ACTIVE* ]]; then
                pass "${device} port ${port} is ACTIVE"
            else
                fail "${device} port ${port} is not ACTIVE: ${state}"
            fi

            nonzero_gid=0
            for gid_file in "${port_dir}/gids/"*; do
                [[ -r "$gid_file" ]] || continue
                gid="$(<"$gid_file")"
                if [[ "$gid" != "0000:0000:0000:0000:0000:0000:0000:0000" ]]; then
                    nonzero_gid=1
                    info "${device} port ${port} GID ${gid_file##*/}: ${gid}"
                fi
            done
            if (( nonzero_gid )); then
                pass "${device} port ${port} has a usable GID"
            else
                fail "${device} port ${port} has no non-zero GID"
            fi
        done
    done

    if (( checked_ports == 0 )); then
        fail "No RDMA port could be matched to interface ${IFACE}"
        return 1
    fi
    return 0
}

check_userspace_verbs() {
    local device output uverbs_found=0 uverbs

    for uverbs in /dev/infiniband/uverbs*; do
        [[ -e "$uverbs" ]] || continue
        uverbs_found=1
        if [[ -r "$uverbs" && -w "$uverbs" ]]; then
            pass "Current user can access ${uverbs}"
        else
            fail "Current user cannot read/write ${uverbs}; check udev permissions or try sudo"
        fi
    done
    (( uverbs_found )) || fail "No /dev/infiniband/uverbs device exists"

    if command -v rdma >/dev/null 2>&1; then
        output="$(rdma link show 2>&1 || true)"
        printf '%s\n' "$output"
        if grep -Fq "netdev ${IFACE}" <<<"$output"; then
            pass "rdma link reports netdev ${IFACE}"
        else
            warn "rdma link did not report netdev ${IFACE}; sysfs mapping was used instead"
        fi
    fi

    if ! command -v ibv_devinfo >/dev/null 2>&1; then
        return 1
    fi

    for device in "${RDMA_DEVICES[@]}"; do
        if output="$(ibv_devinfo -d "$device" 2>&1)"; then
            pass "libibverbs opened RDMA device ${device}"
            awk '/hca_id:|transport:|fw_ver:|node_guid:|state:|active_mtu:|link_layer:/' <<<"$output"
        else
            fail "ibv_devinfo could not open ${device}: ${output}"
        fi
    done
}

check_lustre_rdma() {
    if command -v modinfo >/dev/null 2>&1 && modinfo ko2iblnd >/dev/null 2>&1; then
        pass "Lustre RDMA module ko2iblnd is available for kernel $(uname -r)"
    else
        warn "ko2iblnd is unavailable for kernel $(uname -r); generic RDMA may work, but Lustre --network rdma will not"
    fi

    if command -v lctl >/dev/null 2>&1; then
        local nids
        nids="$(lctl list_nids 2>/dev/null || true)"
        if grep -Eq '@o2ib(0)?$' <<<"$nids"; then
            pass "An o2ib LNet NID is already active"
            printf '%s\n' "$nids"
        else
            info "No active o2ib NID was found. This is normal before the deployment script configures LNet."
        fi
    else
        info "lctl is not installed; skipping the current LNet NID check."
    fi
}

prepare_rping_logs() {
    TMP_DIR="$(mktemp -d /tmp/test-rdma.XXXXXX)" || return 1
    SERVER_LOG="${TMP_DIR}/server.log"
    CLIENT_LOG="${TMP_DIR}/client.log"
}

show_rping_failure() {
    [[ -s "$SERVER_LOG" ]] && { printf '%s\n' '--- rping server ---'; sed 's/^/    /' "$SERVER_LOG"; }
    [[ -s "$CLIENT_LOG" ]] && { printf '%s\n' '--- rping client ---'; sed 's/^/    /' "$CLIENT_LOG"; }
}

run_self_test() {
    info "Running same-host rping test on ${LOCAL_IP}:${PORT}..."
    if (( USING_PVRDMA )); then
        warn "VMware PVRDMA same-VM loopback is not a valid fabric test and can fail during QP creation; skipping it. Use --listen and --peer on two VMs."
        return 0
    fi
    if ! command -v rping >/dev/null 2>&1; then
        warn "rping is missing; install librdmacm-utils or rerun with --no-rping"
        return 0
    fi
    if ! command -v timeout >/dev/null 2>&1; then
        warn "timeout is missing; install coreutils or rerun with --no-rping"
        return 0
    fi
    if [[ ! -e /dev/infiniband/rdma_cm ]]; then
        fail "/dev/infiniband/rdma_cm does not exist"
        return 1
    fi

    prepare_rping_logs || { fail "Unable to create temporary rping logs"; return 1; }
    rping -s -a "$LOCAL_IP" -p "$PORT" -v -V -C "$COUNT" >"$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    sleep 1
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        warn "The local rping server exited before the client connected; same-host RDMA loopback may be unsupported"
        show_rping_failure
        return 0
    fi

    if timeout "$TIMEOUT_SECONDS" \
        rping -c -a "$LOCAL_IP" -I "$LOCAL_IP" -p "$PORT" -v -V -C "$COUNT" >"$CLIENT_LOG" 2>&1; then
        pass "Same-host rping transferred and validated ${COUNT} message(s)"
        sed 's/^/    /' "$CLIENT_LOG"
        return 0
    fi

    warn "Same-host rping failed or timed out after ${TIMEOUT_SECONDS} seconds; use --peer for a definitive fabric test"
    show_rping_failure
    return 0
}

run_peer_test() {
    info "Running rping client from ${LOCAL_IP} to ${PEER_IP}:${PORT}..."
    command -v rping >/dev/null 2>&1 || { fail "rping is missing; install librdmacm-utils"; return 1; }
    command -v timeout >/dev/null 2>&1 || { fail "timeout is missing; install coreutils"; return 1; }

    if command -v ip >/dev/null 2>&1; then
        local route
        route="$(ip route get "$PEER_IP" from "$LOCAL_IP" 2>&1 || true)"
        info "Route to peer: ${route}"
        if ! awk -v iface="$IFACE" \
            '{ for (i=1; i<NF; i++) if ($i == "dev" && $(i+1) == iface) found=1 } END { exit !found }' <<<"$route"; then
            warn "The route to ${PEER_IP} does not appear to use ${IFACE}"
        fi
    fi

    if timeout "$TIMEOUT_SECONDS" \
        rping -c -a "$PEER_IP" -I "$LOCAL_IP" -p "$PORT" -v -V -C "$COUNT"; then
        pass "End-to-end rping transferred and validated ${COUNT} message(s)"
        return 0
    fi
    fail "End-to-end rping failed or timed out after ${TIMEOUT_SECONDS} seconds"
    return 1
}

run_listener() {
    info "Starting persistent rping server at ${LOCAL_IP}:${PORT}; press Ctrl-C to stop."
    command -v rping >/dev/null 2>&1 || { fail "rping is missing; install librdmacm-utils"; return 1; }
    rping -s -a "$LOCAL_IP" -p "$PORT" -v -V -P -C "$COUNT"
}

print_summary_and_exit() {
    printf '\n========== RDMA test summary ==========\n'
    printf 'Interface:  %s\n' "$IFACE"
    printf 'Local IP:   %s\n' "${LOCAL_IP:-not selected}"
    printf 'Mode:       %s\n' "$MODE"
    printf 'PASS/WARN/FAIL: %d/%d/%d\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"

    if (( FAIL_COUNT > 0 )); then
        printf 'Result: FAILED\n'
        printf '=======================================\n'
        exit 1
    fi
    if (( WARN_COUNT > 0 )); then
        printf 'Result: PASSED WITH INCOMPLETE/OPTIONAL CHECKS\n'
        printf '=======================================\n'
        exit 2
    fi
    printf 'Result: PASSED\n'
    printf '=======================================\n'
    exit 0
}

main() {
    parse_args "$@"

    printf '========== Local RDMA diagnostics ==========\n'
    info "Host: $(hostname 2>/dev/null || printf unknown)"
    info "Kernel: $(uname -r)"
    info "This script does not change system configuration."

    command_check ip iproute required || true
    command_check rdma iproute optional || true
    command_check ibv_devices libibverbs-utils optional || true
    command_check ibv_devinfo libibverbs-utils required || true
    command -v ibv_devices >/dev/null 2>&1 && ibv_devices || true

    check_interface || true
    select_local_ip || true
    if discover_rdma_devices; then
        check_rdma_ports || true
        check_userspace_verbs || true
    fi
    check_lustre_rdma

    if [[ -n "$LOCAL_IP" ]]; then
        case "$MODE" in
            self)    run_self_test || true ;;
            inspect) info "rping traffic test skipped by --no-rping." ;;
            peer)    run_peer_test || true ;;
            listen)  run_listener || true ;;
        esac
    elif [[ "$MODE" != "inspect" ]]; then
        fail "Cannot run rping without a valid local IPv4 address"
    fi

    print_summary_and_exit
}

main "$@"
