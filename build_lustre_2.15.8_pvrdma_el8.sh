#!/usr/bin/env bash
#
# Build Lustre 2.15.8 RPMs for the Whamcloud EL8.10 server kernel with a
# VMware PVRDMA FastReg compatibility patch.
#
# Why this build exists:
#   Lustre 2.15.8 normally asks the RDMA provider for 257 FastReg fragments
#   (LNET_MAX_IOV + 1).  The EL8 vmw_pvrdma provider accepts at most 128,
#   so ko2iblnd fails during startup with:
#
#     Failed to allocate ib_fast_reg_mr: -22
#     Can't initialize FMR pool
#
# This script changes:
#   IBLND_MAX_RDMA_FRAGS: 257 -> 128
#   default BRW pages/RPC:       -> 127
#
# The 127-page BRW limit leaves one fragment for the unaligned case.
#
# The script installs build dependencies and creates RPMs. It does NOT install
# the generated RPMs, unload modules, configure LNet, or touch data disks.
#

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="$(basename "$0")"
readonly LUSTRE_VERSION="2.15.8"
readonly SRPM_RELEASE="1"
readonly DEFAULT_KERNEL="4.18.0-553.82.1.el8_lustre.x86_64"
readonly SRPM_NAME="lustre-${LUSTRE_VERSION}-${SRPM_RELEASE}.src.rpm"
readonly SRPM_URL="https://downloads.whamcloud.com/public/lustre/lustre-${LUSTRE_VERSION}/el8.10/server/SRPMS/${SRPM_NAME}"
readonly SRPM_SHA256="e308310031fb7ae78b0995864b273b101af4350a79af2a35e5be68bf117f9693"
readonly E2FSPROGS_REPO_ID="e2fsprogs-wc-1.47.3"
readonly E2FSPROGS_REPO_URL="https://downloads.whamcloud.com/public/e2fsprogs/1.47.3.wc2/el8/"
readonly E2FSPROGS_RPM_VERSION="1.47.3-wc2.el8"
readonly CUSTOM_RELEASE="2.pvrdma128"
readonly PVRDMA_MAX_RDMA_FRAGS="128"
readonly PVRDMA_MAX_BRW_PAGES="127"
readonly MIN_FREE_KIB=$((8 * 1024 * 1024))

TARGET_KERNEL="$DEFAULT_KERNEL"
OUTPUT_DIR=""
WORK_DIR=""
KEEP_WORK=0
SKIP_BUILD_DEPS=0
DISTRO_ID=""
DISTRO_VERSION=""

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF_USAGE
Usage:
  sudo ./${SCRIPT_NAME} [options]

Options:
  --kernel VERSION       Target kernel including architecture.
                         Default: ${DEFAULT_KERNEL}

  --output-dir DIR       Empty/nonexistent directory for generated RPMs.
                         Default: ./lustre-${LUSTRE_VERSION}-pvrdma128-rpms-TIMESTAMP

  --work-dir DIR         Empty/nonexistent build directory.
                         Default: a temporary directory under /var/tmp

  --skip-build-deps      Do not install RPM build dependencies.

  --keep-work            Preserve the extracted and compiled source tree.

  -h, --help             Show this help.

Example:
  sudo ./${SCRIPT_NAME}

This is a PVRDMA-specific compatibility build. Install the matching custom
Lustre modules on every Lustre node that communicates over this o2ib network.
EOF_USAGE
}

on_error() {
    local rc=$?
    printf '[ERROR] Command failed at line %s (exit %s): %s\n' \
        "${BASH_LINENO[0]:-unknown}" "$rc" "${BASH_COMMAND:-unknown}" >&2
    if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
        printf '[INFO] Build directory retained for diagnosis: %s\n' "$WORK_DIR" >&2
        KEEP_WORK=1
    fi
    exit "$rc"
}
trap on_error ERR

cleanup() {
    if [[ "$KEEP_WORK" -eq 0 && -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}
trap cleanup EXIT

parse_args() {
    while (($#)); do
        case "$1" in
            --kernel)
                [[ $# -ge 2 ]] || die "--kernel requires a value"
                TARGET_KERNEL="$2"
                shift 2
                ;;
            --output-dir)
                [[ $# -ge 2 ]] || die "--output-dir requires a value"
                OUTPUT_DIR="$2"
                shift 2
                ;;
            --work-dir)
                [[ $# -ge 2 ]] || die "--work-dir requires a value"
                WORK_DIR="$2"
                shift 2
                ;;
            --skip-build-deps)
                SKIP_BUILD_DEPS=1
                shift
                ;;
            --keep-work)
                KEEP_WORK=1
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

check_os() {
    [[ -r /etc/os-release ]] || die "/etc/os-release not found"
    # shellcheck disable=SC1091
    source /etc/os-release

    DISTRO_ID="${ID:-unknown}"
    DISTRO_VERSION="${VERSION_ID:-unknown}"

    case "$DISTRO_ID" in
        rhel|rocky|almalinux|ol) ;;
        *)
            die "Supported systems: RHEL/Rocky/AlmaLinux/Oracle Linux 8.10; detected ID=${DISTRO_ID}"
            ;;
    esac

    [[ "$DISTRO_VERSION" == "8.10" ]] || die \
        "EL 8.10 is required; detected VERSION_ID=${DISTRO_VERSION}"
    [[ "$(uname -m)" == "x86_64" ]] || die "Only x86_64 is supported"
    [[ "$TARGET_KERNEL" == *.x86_64 ]] || die \
        "--kernel must include the .x86_64 architecture suffix"
}

make_directories() {
    local timestamp
    timestamp="$(date +%Y%m%d-%H%M%S)"

    if [[ -z "$OUTPUT_DIR" ]]; then
        OUTPUT_DIR="${PWD}/lustre-${LUSTRE_VERSION}-pvrdma128-rpms-${timestamp}"
    fi

    if [[ -e "$OUTPUT_DIR" ]]; then
        [[ -d "$OUTPUT_DIR" ]] || die "Output path is not a directory: $OUTPUT_DIR"
        [[ -z "$(find "$OUTPUT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]] || die \
            "Output directory must be empty: $OUTPUT_DIR"
    else
        mkdir -p -- "$OUTPUT_DIR"
    fi
    OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd -P)"

    if [[ -z "$WORK_DIR" ]]; then
        WORK_DIR="$(mktemp -d /var/tmp/lustre-${LUSTRE_VERSION}-pvrdma128-build.XXXXXX)"
    else
        [[ ! -e "$WORK_DIR" ]] || die "Work directory already exists: $WORK_DIR"
        mkdir -p -- "$WORK_DIR"
    fi
    WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"
}

check_free_space() {
    local available_kib
    available_kib="$(df -Pk "$WORK_DIR" | awk 'NR == 2 {print $4}')"
    [[ "$available_kib" =~ ^[0-9]+$ ]] || die \
        "Could not determine free space for $WORK_DIR"
    (( available_kib >= MIN_FREE_KIB )) || die \
        "At least 8 GiB free space is required in $WORK_DIR"
}

enable_builder_repo() {
    case "$DISTRO_ID" in
        rhel)
            if command -v subscription-manager >/dev/null 2>&1 &&
               subscription-manager identity >/dev/null 2>&1; then
                log "Enabling RHEL CodeReady Builder..."
                subscription-manager repos \
                    --enable=codeready-builder-for-rhel-8-x86_64-rpms >/dev/null
            else
                warn "RHEL is not registered; required build packages must already be available."
            fi
            ;;
        rocky|almalinux)
            if dnf repolist all 2>/dev/null | awk '{print $1}' | grep -qx powertools; then
                dnf config-manager --set-enabled powertools
            elif dnf repolist all 2>/dev/null | awk '{print $1}' | grep -qx crb; then
                dnf config-manager --set-enabled crb
            else
                warn "Neither powertools nor crb was found."
            fi
            ;;
        ol)
            if dnf repolist all 2>/dev/null | awk '{print $1}' |
               grep -qx ol8_codeready_builder; then
                dnf config-manager --set-enabled ol8_codeready_builder
            else
                warn "Repository ol8_codeready_builder was not found."
            fi
            ;;
    esac
}

install_basic_build_tools() {
    [[ "$SKIP_BUILD_DEPS" -eq 0 ]] || return 0

    log "Installing basic RPM build tools..."
    dnf install -y \
        ca-certificates \
        coreutils \
        curl \
        dnf-plugins-core \
        kernel-rpm-macros \
        patch \
        redhat-rpm-config \
        rpm-build \
        rpmdevtools \
        tar

    enable_builder_repo
}

check_kernel_rpm_macros() {
    local expanded

    expanded="$(rpm --eval '%{?kernel_module_package_buildreqs}')"
    [[ -n "$expanded" ]] || die \
        "RPM kernel module macros are unavailable. Install kernel-rpm-macros."

    [[ "$(rpm --eval '%{?kernel_module_package:defined}')" == "defined" ]] ||
        die "The %kernel_module_package RPM macro is unavailable."
}

install_matching_e2fsprogs_devel() {
    local installed_version=""
    local package="e2fsprogs-devel-${E2FSPROGS_RPM_VERSION}.x86_64"

    [[ "$SKIP_BUILD_DEPS" -eq 0 ]] || return 0

    installed_version="$(
        rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' e2fsprogs-devel \
            2>/dev/null || true
    )"
    if grep -Fxq "${E2FSPROGS_RPM_VERSION}.x86_64" <<<"$installed_version"; then
        return 0
    fi

    log "Installing matching Whamcloud e2fsprogs development package..."
    if dnf repolist all 2>/dev/null | awk '{print $1}' |
       grep -qx "$E2FSPROGS_REPO_ID"; then
        dnf install -y \
            --enablerepo="$E2FSPROGS_REPO_ID" \
            "$package"
    else
        log "Using temporary Whamcloud repository: ${E2FSPROGS_REPO_URL}"
        dnf install -y \
            --repofrompath="${E2FSPROGS_REPO_ID},${E2FSPROGS_REPO_URL}" \
            --setopt="${E2FSPROGS_REPO_ID}.gpgcheck=0" \
            --enablerepo="$E2FSPROGS_REPO_ID" \
            "$package"
    fi

    rpm -q "$package" >/dev/null 2>&1 || die \
        "Matching package was not installed: $package"
}

ensure_kernel_headers() {
    local build_link="/lib/modules/${TARGET_KERNEL}/build"

    if [[ ! -e "$build_link" && "$SKIP_BUILD_DEPS" -eq 0 ]]; then
        log "Installing kernel headers for ${TARGET_KERNEL}..."
        if ! dnf install -y "kernel-devel-${TARGET_KERNEL}"; then
            warn "Normal repositories did not provide the target kernel-devel package."
            if dnf repolist all 2>/dev/null | awk '{print $1}' |
               grep -qx lustre-2.15.8-server; then
                dnf install -y --enablerepo=lustre-2.15.8-server \
                    "kernel-devel-${TARGET_KERNEL}"
            else
                die "Install kernel-devel-${TARGET_KERNEL} and run the script again."
            fi
        fi
    fi

    [[ -d "$build_link" ]] || die \
        "Kernel build directory is missing: ${build_link}"
}

download_and_extract_srpm() {
    local topdir="$WORK_DIR/rpmbuild"
    local srpm="$WORK_DIR/$SRPM_NAME"

    mkdir -p "$topdir"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

    log "Downloading official Whamcloud source RPM..."
    curl --fail --location --retry 3 --output "$srpm" "$SRPM_URL"

    log "Verifying source RPM SHA-256..."
    printf '%s  %s\n' "$SRPM_SHA256" "$srpm" | sha256sum --check --status ||
        die "Source RPM checksum verification failed: $srpm"

    log "Extracting source RPM..."
    rpm -ivh --nodeps --define "_topdir ${topdir}" "$srpm"

    [[ -f "$topdir/SPECS/lustre.spec" ]] || die "lustre.spec was not extracted"
    [[ -f "$topdir/SOURCES/lustre-${LUSTRE_VERSION}.tar.gz" ]] || die \
        "Lustre source tarball was not extracted"
}

patch_source() {
    local topdir="$WORK_DIR/rpmbuild"
    local source_root="$WORK_DIR/source"
    local source_dir="$source_root/lustre-${LUSTRE_VERSION}"
    local source_tar="$topdir/SOURCES/lustre-${LUSTRE_VERSION}.tar.gz"
    local spec="$topdir/SPECS/lustre.spec"

    mkdir -p "$source_root"
    tar -xzf "$source_tar" -C "$source_root"

    [[ -f "$source_dir/lnet/klnds/o2iblnd/o2iblnd.h" ]] || die \
        "o2iblnd.h was not found in the source"
    [[ -f "$source_dir/lustre/ldlm/ldlm_lib.c" ]] || die \
        "ldlm_lib.c was not found in the source"

    log "Applying VMware PVRDMA FastReg compatibility patch..."
    patch -d "$source_dir" -p1 <<EOF_PATCH
--- a/lnet/klnds/o2iblnd/o2iblnd.h
+++ b/lnet/klnds/o2iblnd/o2iblnd.h
@@ -117,8 +117,13 @@
 
 /* max size of queued messages (inc hdr) */
 #define IBLND_MSG_SIZE              (4<<10)
-/* max # of fragments supported. + 1 for unaligned case */
-#define IBLND_MAX_RDMA_FRAGS        (LNET_MAX_IOV + 1)
+/*
+ * VMware PVRDMA on EL8 rejects ib_alloc_mr() requests above 128 SG entries.
+ * Keep the o2iblnd FastReg pool and peer negotiation within that provider
+ * limit.  The corresponding default BRW limit is 127 pages, leaving one
+ * fragment for the unaligned case.
+ */
+#define IBLND_MAX_RDMA_FRAGS        ${PVRDMA_MAX_RDMA_FRAGS}
 
 /************************/
 /* derived constants... */
--- a/lustre/ldlm/ldlm_lib.c
+++ b/lustre/ldlm/ldlm_lib.c
@@ -478,10 +478,14 @@
 	cli->cl_dirty_max_pages = 0;
 
 	/*
-	 * Set it to possible maximum size. It may be reduced by ocd_brw_size
-	 * from OFD after connecting.
+	 * VMware PVRDMA supports at most 128 FastReg SG entries.  Limit the
+	 * default transfer to 127 pages so the unaligned case can consume one
+	 * additional fragment.  It may be reduced further by ocd_brw_size from
+	 * OFD after connecting.
 	 */
-	cli->cl_max_pages_per_rpc = PTLRPC_MAX_BRW_PAGES;
+	cli->cl_max_pages_per_rpc =
+		min_t(unsigned int, PTLRPC_MAX_BRW_PAGES,
+		      ${PVRDMA_MAX_BRW_PAGES}U);
 
 	cli->cl_max_short_io_bytes = OBD_DEF_SHORT_IO_BYTES;
 
EOF_PATCH

    grep -Fq "#define IBLND_MAX_RDMA_FRAGS        ${PVRDMA_MAX_RDMA_FRAGS}" \
        "$source_dir/lnet/klnds/o2iblnd/o2iblnd.h" ||
        die "o2iblnd fragment patch verification failed"
    grep -Fq "${PVRDMA_MAX_BRW_PAGES}U);" \
        "$source_dir/lustre/ldlm/ldlm_lib.c" ||
        die "BRW page limit patch verification failed"

    log "Setting custom RPM release and disabling nonessential test artifacts..."
    sed -i \
        -e "s/^Release: 1%{?dist}$/Release: ${CUSTOM_RELEASE}%{?dist}/" \
        -e 's/^%bcond_without lustre_tests$/%bcond_with lustre_tests/' \
        -e 's/^%bcond_without lustre_iokit$/%bcond_with lustre_iokit/' \
        -e 's/^%bcond_without static$/%bcond_with static/' \
        -e 's/^%bcond_without mpi$/%bcond_with mpi/' \
        "$spec"

    grep -Fqx "Release: ${CUSTOM_RELEASE}%{?dist}" "$spec" ||
        die "Custom RPM release patch failed"

    tar -czf "${source_tar}.new" -C "$source_root" "lustre-${LUSTRE_VERSION}"
    mv -f "${source_tar}.new" "$source_tar"
}

install_spec_build_dependencies() {
    local spec="$WORK_DIR/rpmbuild/SPECS/lustre.spec"

    [[ "$SKIP_BUILD_DEPS" -eq 0 ]] || {
        warn "Skipping dependency installation; rpmbuild will report missing packages."
        return 0
    }

    log "Installing Lustre build dependencies from the patched spec..."
    dnf builddep -y "$spec"
}

build_rpms() {
    local topdir="$WORK_DIR/rpmbuild"
    local spec="$topdir/SPECS/lustre.spec"

    log "Building Lustre ${LUSTRE_VERSION} RPMs for ${TARGET_KERNEL}..."
    rpmbuild -ba \
        --define "_topdir ${topdir}" \
        --define "kver ${TARGET_KERNEL}" \
        --without lustre_tests \
        --without lustre_iokit \
        --without mpi \
        --without static \
        "$spec"
}

collect_and_verify_results() {
    local topdir="$WORK_DIR/rpmbuild"
    local rpm_count
    local module_rpm=""

    find "$topdir/RPMS" "$topdir/SRPMS" -type f \
        \( -name '*.rpm' -o -name '*.src.rpm' \) \
        -exec cp -a -t "$OUTPUT_DIR" {} +

    rpm_count="$(find "$OUTPUT_DIR" -maxdepth 1 -type f -name '*.rpm' | wc -l)"
    (( rpm_count > 0 )) || die "No RPM files were produced"

    module_rpm="$(find "$OUTPUT_DIR" -maxdepth 1 -type f \
        -name 'kmod-lustre-[0-9]*.rpm' ! -name '*ldiskfs*' ! -name '*tests*' |
        head -n 1)"
    [[ -n "$module_rpm" ]] || die "The kmod-lustre RPM was not produced"

    rpm -qlp "$module_rpm" | grep -q '/ko2iblnd\.ko' || die \
        "The generated kmod-lustre RPM does not contain ko2iblnd.ko"

    (
        cd "$OUTPUT_DIR"
        sha256sum ./*.rpm > SHA256SUMS
    )

    cat > "$OUTPUT_DIR/INSTALL-NOTES.txt" <<EOF_NOTES
Lustre ${LUSTRE_VERSION} VMware PVRDMA compatibility build
=========================================================

Target kernel: ${TARGET_KERNEL}
Custom release: ${CUSTOM_RELEASE}
o2iblnd FastReg fragments: ${PVRDMA_MAX_RDMA_FRAGS}
Default BRW pages per RPC: ${PVRDMA_MAX_BRW_PAGES}

These RPMs were built to avoid the vmw_pvrdma FastReg limit that causes:
  Failed to allocate ib_fast_reg_mr: -22
  Can't initialize FMR pool

Important:
  1. Install the matching custom Lustre module RPMs on every Lustre node
     communicating through this o2ib/PVRDMA network.
  2. Unmount Lustre targets/clients and stop LNet before replacing modules.
  3. Do not mix loaded stock and custom ko2iblnd modules in the same fabric.
  4. This is a compatibility workaround and may reduce maximum per-RPC I/O
     size. Test with ib_write_bw, lnetctl ping and real Lustre I/O.

The build script itself did not install or load these RPMs.
EOF_NOTES

    log "Build completed successfully."
    log "Generated ${rpm_count} RPM file(s): ${OUTPUT_DIR}"
    log "Checksums: ${OUTPUT_DIR}/SHA256SUMS"
    log "Installation notes: ${OUTPUT_DIR}/INSTALL-NOTES.txt"
}

main() {
    parse_args "$@"
    require_root
    check_os
    make_directories
    check_free_space

    log "Lustre version: ${LUSTRE_VERSION}"
    log "Target kernel: ${TARGET_KERNEL}"
    log "Work directory: ${WORK_DIR}"
    log "Output directory: ${OUTPUT_DIR}"

    install_basic_build_tools
    check_kernel_rpm_macros
    install_matching_e2fsprogs_devel
    ensure_kernel_headers
    download_and_extract_srpm
    patch_source
    install_spec_build_dependencies
    build_rpms
    collect_and_verify_results
}

main "$@"
