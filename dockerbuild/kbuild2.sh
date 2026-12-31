#!/usr/bin/env bash
# kbuild2 - builds upstream Linux kernels as Debian packages (runs inside the kernel-deb container).
#
# Modes:   (default) build    build one flavor, leave zips + a build record in $RELEASEDIR
#          --upload           push the debs of a built version to packagecloud (and Nexus with --nexus)
#          --publish          commit configs, tag and create the GitHub release for a built version
#          --page             start the website deploy without publishing anything
#          --menuconfig       interactive config editing
#          --clean            remove build leftovers
set -euo pipefail
IFS=$'\n\t'

# --- Paths and constants ---
CONFIG_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.json"
SCRIPT_NAME="$(basename "$0")"
KEYS_DIR="${KEYS_DIR:-/keys}"
SIGNING_KEY="${KEYS_DIR}/signing_key.pem"
SIGNING_CERT="${KEYS_DIR}/signing_cert.pem"
GITREPO="${GITREPO:-/gitrepo}"
PUBLIC_CERT="certs/kernel-deb-signing.der"   # relative to $GITREPO
DEFAULT_SUFFIX="toeirei"
THROWAWAY_KEY="certs/signing_key.pem"        # kernel default: generated per build

REQUIRED_TOOLS=(curl tar zip unzip sha256sum jq make)

# --- Options (set by parse_args / parse_config) ---
MODE="build"
USE_LLVM=false
FORCE_GCC=false
USE_LTO=false
USE_RT=false
USE_VM=false
ADD_PATCHES=false
UPLOAD_NEXUS=false
ALLOW_UNSIGNED=false
FORCE_REBUILD=false
EXIT_SKIPPED=3   # build skipped on purpose (already built); the Makefile treats it as "nothing to do"
PRUNE_KEEP=2
KERNEL_VERSION=""
SUFFIX=""
NTFY_URL=""
SIGNED="no"

ARCH="${ARCH:-x86_64}"
CROSS_COMPILE="${CROSS_COMPILE:-}"

# --- Logging ---
declare -A LOG_LEVELS=([DEBUG]=0 [INFO]=1 [WARN]=2 [ERROR]=3 [FATAL]=4)
DEFAULT_NOTIFY_LEVEL=${DEFAULT_NOTIFY_LEVEL:-2} # WARN and above go to ntfy

log() {
    local message="$1"
    local level="${2:-DEBUG}"
    local level_value=${LOG_LEVELS[$level]:-0}
    echo "[$level] $message"
    if [[ -n "$NTFY_URL" && $level_value -ge $DEFAULT_NOTIFY_LEVEL ]]; then
        curl --max-time 10 -sL -H "Title: ${SCRIPT_NAME:-kbuild2}" -d "$message" "$NTFY_URL" >/dev/null || true
    fi
}

fatal() {
    log "$*" "FATAL" >&2
    exit 1
}

is_true() {
    case "${1,,}" in
        1|true|yes|on) return 0 ;;
        *) return 1 ;;
    esac
}

check_required_tools() {
    local missing=() tool
    for tool in "${REQUIRED_TOOLS[@]}"; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    [[ ${#missing[@]} -eq 0 ]] || fatal "Missing required tools: ${missing[*]}"
}

# --- Small helpers used everywhere ---

# Debian architecture for the kernel ARCH.
deb_arch() {
    case "$ARCH" in
        x86_64) echo "amd64" ;;
        arm64)  echo "arm64" ;;
        *) fatal "Cannot determine Debian architecture for ARCH=${ARCH}" ;;
    esac
}

# Build flavor: rt wins over vm, vm over vanilla.
flavor() {
    if [[ "$USE_RT" == true ]]; then echo "rt"
    elif [[ "$USE_VM" == true ]]; then echo "vm"
    else echo "vanilla"
    fi
}

suffix() { echo "${SUFFIX:-$DEFAULT_SUFFIX}"; }

# Baseline config for the current flavor/arch (arch-specific preferred).
baseline_config() {
    local arch_cfg
    arch_cfg="${CONFIGDIR}/$(flavor)-${ARCH}.config"
    local generic_cfg
    generic_cfg="${CONFIGDIR}/$(flavor).config"
    if [[ -f "$arch_cfg" ]]; then
        echo "$arch_cfg"
    elif [[ -z "$CROSS_COMPILE" && -f "$generic_cfg" ]]; then
        echo "$generic_cfg"
    fi
}

# All make variables for this build, one per line. Used for olddefconfig,
# menuconfig, the build and packaging, so every step sees the same toolchain.
make_args() {
    local wrapper="" word cc
    # ccopts is a compiler *wrapper* (e.g. "ccache"); older configs said "ccache gcc",
    # so drop any compiler names and choose the compiler here.
    local IFS=' '
    for word in ${CCOPTS:-}; do
        case "$word" in gcc|clang|gcc-*|clang-*) ;; *) wrapper+="${wrapper:+ }$word" ;; esac
    done

    echo "ARCH=${ARCH}"
    echo "CROSS_COMPILE=${CROSS_COMPILE}"
    echo "LOCALVERSION=-$(suffix)"
    if [[ "$USE_LLVM" == true ]]; then
        local v="${LLVM_VERSION:+-${LLVM_VERSION}}"
        echo "LLVM=${v:-1}"
        echo "CC=${wrapper:+$wrapper }clang${v}"
        echo "HOSTCC=${wrapper:+$wrapper }clang${v}"
    else
        cc="gcc"
        echo "CC=${wrapper:+$wrapper }${CROSS_COMPILE}${cc}"
        echo "HOSTCC=${wrapper:+$wrapper }${cc}"
        if [[ -n "${LD:-}" ]]; then
            if command -v "$LD" >/dev/null 2>&1; then
                echo "LD=${LD}"
            else
                log "Requested linker '${LD}' not found; using the default" "WARN"
            fi
        fi
    fi
}

# Runs make in $SOURCEDIR with the shared arguments plus the given targets.
kmake() {
    local args
    mapfile -t args < <(make_args)
    make -C "$SOURCEDIR" -j"$(nproc)" "${args[@]}" "$@"
}

# --- Configuration ---

parse_config() {
    [[ -f "$CONFIG_FILE" ]] || fatal "$CONFIG_FILE not found (copy config.json.sample and fill it in)"
    jq empty "$CONFIG_FILE" 2>/dev/null || fatal "Invalid JSON in $CONFIG_FILE"

    cfg() { jq -r --arg k "$1" '.[$k] // empty | tostring' "$CONFIG_FILE"; }
    BUILDPATH=$(cfg buildpath);   BUILDPATH="${BUILDPATH:-/build}"
    CONFIGDIR=$(cfg configdir);   CONFIGDIR="${CONFIGDIR:-/config}"
    RELEASEDIR=$(cfg releasedir); RELEASEDIR="${RELEASEDIR:-/release}"
    PATCHDIR=$(cfg patchdir);     PATCHDIR="${PATCHDIR:-/patches}"
    CCOPTS=$(cfg ccopts)
    HOMEPAGE=$(cfg homepage)
    MAINTAINER=$(cfg maintainer)
    CURL_OPTS=$(cfg curl_opts);   CURL_OPTS="${CURL_OPTS:--sL}"
    PACKAGECLOUD_DEB=$(cfg packagecloud_deb)
    PACKAGECLOUD_DEB2=$(cfg packagecloud_deb2)
    NEXUS_USER=$(cfg nexus_user)
    NEXUS_PW=$(cfg nexus_pass)
    NEXUS_REPO=$(cfg nexus_repo)
    NTFY_URL=$(cfg ntfy_url)
    LD=$(cfg ld)
    GH_TOKEN=$(cfg gh_token)
    SITE_DISPATCH_URL=$(cfg site_dispatch_url)
    SITE_DISPATCH_TOKEN=$(cfg site_dispatch_token)
    is_true "$(cfg llvm)" && USE_LLVM=true

    local ccache_size
    ccache_size=$(cfg ccache_size)
    export CCACHE_MAXSIZE="${ccache_size:-25G}"
}

detect_latest_kernel() {
    local releases_json version
    releases_json=$(curl --max-time 30 ${CURL_OPTS:- -sL} https://www.kernel.org/releases.json) || {
        echo "Failed to fetch releases from kernel.org" >&2
        return 1
    }
    version=$(echo "$releases_json" | \
        jq -r '.releases[] | select((.moniker == "mainline" or .moniker == "stable") and (.iseol == false or .iseol == null) and (.version | test("-rc") | not)) | .version' | \
        sort -V | tail -n1 | sed 's/^v//')
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        echo "Invalid version format detected" >&2
        return 1
    fi
    echo "$version"
}

# Version for build/menuconfig: the one given, else the latest stable from kernel.org.
ensure_build_version() {
    if [[ -z "$KERNEL_VERSION" ]]; then
        log "No version specified, detecting the latest stable version..."
        KERNEL_VERSION=$(detect_latest_kernel) || fatal "Could not determine the latest kernel version"
        log "Detected latest stable version: $KERNEL_VERSION"
    fi
}

# Version for --upload/--publish: the one given, else the last one built here.
resolve_built_version() {
    if [[ -z "$KERNEL_VERSION" ]]; then
        [[ -f "$RELEASEDIR/.last-version" ]] || fatal "No version given and no $RELEASEDIR/.last-version; build first or pass a version"
        KERNEL_VERSION=$(<"$RELEASEDIR/.last-version")
        log "Using last built version: $KERNEL_VERSION" "INFO"
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --llvm) USE_LLVM=true ;;
            --gcc) FORCE_GCC=true ;;
            --lto) USE_LTO=true ;;
            --rt) USE_RT=true ;;
            --vm) USE_VM=true ;;
            --add-patches) ADD_PATCHES=true ;;
            --upload) MODE="upload" ;;
            --publish) MODE="publish" ;;
            --page) MODE="page" ;;
            --menuconfig) MODE="menuconfig" ;;
            --clean|--cleanup) MODE="clean" ;;
            --prune) MODE="prune" ;;
            --keep)
                shift; [[ "${1:-}" =~ ^[0-9]+$ ]] || fatal "--keep requires a number"
                PRUNE_KEEP="$1" ;;
            --nexus) UPLOAD_NEXUS=true ;;
            --allow-unsigned) ALLOW_UNSIGNED=true ;;
            --force) FORCE_REBUILD=true ;;
            --arch)
                shift; [[ $# -gt 0 ]] || fatal "--arch requires an argument"
                ARCH="$1" ;;
            --cross-compile)
                shift; [[ $# -gt 0 ]] || fatal "--cross-compile requires an argument"
                CROSS_COMPILE="$1" ;;
            --suffix)
                shift; [[ $# -gt 0 ]] || fatal "--suffix requires an argument"
                SUFFIX="$1" ;;
            -h|--help) usage ;;
            [0-9]*.[0-9]*) KERNEL_VERSION="$1" ;;
            *) fatal "Unknown option: $1" ;;
        esac
        shift
    done
    return 0
}

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [version] [options]

Modes (default: build):
  --upload                 Push the debs of a built version to packagecloud
  --publish                Commit configs, tag and create the GitHub release
  --page                   Start the website deploy (needs site_dispatch_* in config.json)
  --menuconfig             Edit a config interactively
  --clean                  Remove build leftovers
  --prune [--keep N]       Delete all but the newest N versions (default 2) from release and build dirs
  (--upload/--publish use the last built version unless one is given)

Build options:
  --vm | --rt              Flavor (default: vanilla)
  --llvm | --gcc           Toolchain (default: "llvm" in config.json)
  --lto                    ThinLTO (LLVM only; slow, defeats much of ccache)
  --add-patches            Apply patches from patchdir
  --arch <arch>            Target architecture (x86_64, arm64)
  --cross-compile <prefix> Cross toolchain prefix (e.g. aarch64-linux-gnu-)
  --suffix <str>           Local version suffix (default: ${DEFAULT_SUFFIX})
  --force                  Rebuild without asking, even if this version is already in the release dir

Upload/publish options:
  --nexus                  Also upload to Nexus
  --allow-unsigned         Accept packages not signed with the stable key
EOF
    exit 0
}

##
# Takes a raw config diff file and enriches it with Markdown formatting.
# It categorizes changes (added, removed, changed values), identifies important
# subsystem or driver changes, and wraps large sections in <details> tags
# to make the output more readable in GitHub releases.
# @param $1 Path to the raw diff file.
##
enrich_diff_markdown() {
    local diff_file=$1
    # Validate input
    if [[ ! -f "$diff_file" ]]; then
        echo "* Diff file not found: $diff_file" >&2
        return 1
    fi
    if [[ ! -s "$diff_file" ]]; then
        echo "* No configuration changes detected"
        return 0
    fi

    local pahole_patterns="PAHOLE|BTF|DEBUG_INFO"
    local version_patterns="VERSION|RELEASE|GCC|CLANG|RUSTC|LLVM"
    local important_patterns="KVM|SECURITY|SELINUX|APPARMOR|MODULE|DRM|NET|SCHED|PCI|USB|VIRTIO|MEMORY|CPU|ACPI|EFI"
    local driver_patterns="_DRIVER|_HCD|_UDC|_HID|_INPUT|_TOUCHSCREEN|_WATCHDOG|_PHY|_GPIO"
    
    local added removed changed pahole_changes version_changes important_changes driver_changes

    # With 'set -o pipefail', a grep pipeline will fail if any grep command finds no matches.
    # We use an 'if' statement to safely capture the output or set it to an empty string on failure.
    if ! added=$(grep -E '^\+[^+]' "$diff_file" | grep -vE "$version_patterns"); then added=""; fi
    if ! removed=$(grep -E '^\-[^-]' "$diff_file" | grep -vE "$version_patterns"); then removed=""; fi
    if ! changed=$(grep -E '^[+-][^+-]' "$diff_file" | grep -vE "$version_patterns" | \
              sed -E 's/^[+-]([^=]+)=.*/\1/' | sort | uniq -c | awk '$1==2{print $2}'); then
        changed=""
    fi

    # For single grep commands, '|| true' is sufficient to prevent script exit on no match.
    pahole_changes=$(grep -E "$pahole_patterns" "$diff_file" || true)
    version_changes=$(grep -E "$version_patterns" "$diff_file" || true)
    important_changes=$(grep -E "$important_patterns" "$diff_file" || true)
    driver_changes=$(grep -E "$driver_patterns" "$diff_file" || true)

    local added_count removed_count changed_count pahole_count version_count important_count driver_count total_changes
    added_count=$(echo "$added" | grep -c '[^[:space:]]' || true)
    removed_count=$(echo "$removed" | grep -c '[^[:space:]]' || true)
    changed_count=$(echo "$changed" | grep -c '[^[:space:]]' || true)
    pahole_count=$(echo "$pahole_changes" | grep -c '[^[:space:]]' || true)
    version_count=$(echo "$version_changes" | grep -c '[^[:space:]]' || true)
    important_count=$(echo "$important_changes" | grep -c '[^[:space:]]' || true)
    driver_count=$(echo "$driver_changes" | grep -c '[^[:space:]]' || true)
    total_changes=$(wc -l < "$diff_file")

    local is_major_jump=0
    [[ $total_changes -gt 500 ]] && is_major_jump=1

    echo ""
    echo "### Configuration Changes Analysis"
    echo ""
    echo "* **Total changes:** ${total_changes}"
    echo "  - (+) ${added_count} added"
    echo "  - (-) ${removed_count} removed"
    echo "  - (~) ${changed_count} changed"
    [[ $pahole_count -gt 0 ]] && echo "  - (⚙) ${pahole_count} debug/format changes"
    [[ $important_count -gt 0 ]] && echo "  - (⚠) ${important_count} subsystem changes"
    [[ $driver_count -gt 0 ]] && echo "  - (🚗) ${driver_count} driver changes"

    [[ $is_major_jump -eq 1 ]] && {
        echo ""
        echo "> **Major Version Jump Detected**  "
        echo "> This appears to be a significant version upgrade. Focus on subsystem changes below."
    }

    [[ $pahole_count -gt 0 ]] && {
        echo ""
        echo "#### Debug/Format Changes"
        echo ""
        while IFS= read -r line; do
            [[ "$line" == +* ]] && echo "* [+] ${line:1}"
            [[ "$line" == -* ]] && echo "* [-] ${line:1}"
        done <<< "$pahole_changes"
    }

    [[ $important_count -gt 0 ]] && {
        echo ""
        echo "#### Subsystem Changes"
        echo ""
        if [[ $important_count -gt 15 ]]; then
            echo "*Showing top 15 of ${important_count} changes*  "
            echo ""
            while IFS= read -r line; do
                [[ "$line" == +* ]] && echo "* [+] ${line:1}"
                [[ "$line" == -* ]] && echo "* [-] ${line:1}"
            done <<< "$(echo "$important_changes" | head -15)"
            echo ""
            echo "<details>"
            echo "<summary>Show all ${important_count} changes</summary>"
            echo ""
            while IFS= read -r line; do
                [[ "$line" == +* ]] && echo "* [+] ${line:1}"
                [[ "$line" == -* ]] && echo "* [-] ${line:1}"
            done <<< "$important_changes"
            echo "</details>"
        else
            while IFS= read -r line; do
                [[ "$line" == +* ]] && echo "* [+] ${line:1}"
                [[ "$line" == -* ]] && echo "* [-] ${line:1}"
            done <<< "$important_changes"
        fi
    }

    [[ $driver_count -gt 0 ]] && {
        echo ""
        echo "#### Driver Changes"
        echo ""
        echo "*${driver_count} driver-related changes detected*  "
        echo ""
        echo "<details>"
        echo "<summary>Driver change details</summary>"
        echo ""
        while IFS= read -r line; do
            [[ "$line" == +* ]] && echo "* [+] ${line:1}"
            [[ "$line" == -* ]] && echo "* [-] ${line:1}"
        done <<< "$driver_changes"
        echo "</details>"
    }

    [[ $changed_count -gt 0 ]] && {
        echo ""
        echo "#### Changed Option Values"
        echo ""
        while IFS= read -r opt; do
            # Skip empty lines that might result from the pipeline
            [[ -z "$opt" ]] && continue
            local old_val new_val
            old_val=$( (grep -E "^-${opt}=" "$diff_file" | head -1 | cut -d= -f2-) || true)
            new_val=$( (grep -E "^\+${opt}=" "$diff_file" | head -1 | cut -d= -f2-) || true)
            [[ -z "$old_val" ]] && old_val="(not set)"
            [[ -z "$new_val" ]] && new_val="(not set)"
            echo "* [~] ${opt}=${old_val} → ${new_val}"
        done <<< "$changed"
    }

    [[ $version_count -gt 0 ]] && {
        echo ""
        echo "#### Version/Trivial Changes"
        echo ""
        if [[ $version_count -gt 5 ]]; then
            echo "*Showing 3 of ${version_count} changes*  "
            echo ""
            while IFS= read -r line; do
                echo "* [↻] ${line:1}"
            done <<< "$(echo "$version_changes" | head -3)"
            echo ""
            echo "<details>"
            echo "<summary>Show all ${version_count} changes</summary>"
            echo ""
            while IFS= read -r line; do
                echo "* [↻] ${line:1}"
            done <<< "$version_changes"
            echo "</details>"
        else
            while IFS= read -r line; do
                echo "* [↻] ${line:1}"
            done <<< "$version_changes"
        fi
    }
}
##
# Validates that a downloaded file is a valid tarball and not an error page.
# Checks file size, magic bytes, and tarball listability.
# @param $1 Path to the tarball file
# @param $2 Compression format (xz or zst)
# Returns 0 if valid, 1 if invalid
##
validate_tarball() {
    local tarball_path="$1"
    local tar_ext="$2"

    # Check if file exists
    if [[ ! -f "$tarball_path" ]]; then
        return 1
    fi

    # Check file size - error pages are typically < 10KB
    local file_size
    file_size=$(stat -f%z "$tarball_path" 2>/dev/null || stat -c%s "$tarball_path" 2>/dev/null) || file_size=""
    if [[ -z "$file_size" ]] || ! [[ "$file_size" =~ ^[0-9]+$ ]]; then
        log "Could not determine file size (stat command failed). Skipping size check." "WARN"
    elif [[ $file_size -lt 10240 ]]; then
        log "Downloaded file is suspiciously small (${file_size} bytes). Likely an error page." "WARN"
        return 1
    else
        log "File size check passed: ${file_size} bytes" "DEBUG"
    fi

    # Check magic bytes using file command if available (informational only)
    if command -v file >/dev/null 2>&1; then
        local file_type
        file_type=$(file "$tarball_path")
        case "$tar_ext" in
            xz)
                if ! grep -qi "xz" <<<"$file_type"; then
                    log "File type detection says: $file_type (expected XZ). Proceeding with tar test." "DEBUG"
                fi
                ;;
            zst)
                if ! grep -qiE "zstandard|zst" <<<"$file_type"; then
                    log "File type detection says: $file_type (expected Zstandard). Proceeding with tar test." "DEBUG"
                fi
                ;;
        esac
    fi

    # Try to list tarball contents as a final sanity check
    local list_cmd
    case "$tar_ext" in
        xz)  list_cmd=("tar" "-tJf" "$tarball_path") ;;
        zst) list_cmd=("tar" "--zstd" "-tf" "$tarball_path") ;;
    esac

    if ! "${list_cmd[@]}" >/dev/null 2>&1; then
        log "Cannot list tarball contents. File may be corrupted or invalid. Tried: ${list_cmd[*]}" "WARN"
        return 1
    fi

    log "Tarball validation successful for $tar_ext format"
    return 0
}

##
# Fetches the kernel source tarball for the specified KERNEL_VERSION.
# It first checks if the tarball already exists locally. If not, it attempts
# to download it from kernel.org, trying both .xz and .zst formats.
# It also includes a retry mechanism in case of a corrupt download.
##
fetch_sources() {
    mkdir -p "$BUILDPATH" "$RELEASEDIR"
    local major_version="${KERNEL_VERSION%%.*}"
    local base_url="https://cdn.kernel.org/pub/linux/kernel/v${major_version}.x"
    local tarball="linux-${KERNEL_VERSION}.tar"
    local tar_ext=""
    local srcdir="${BUILDPATH}/linux-${KERNEL_VERSION}"

    log "Preparing to fetch kernel sources for version: ${KERNEL_VERSION}"

    # Check if an existing tarball is present and validate it
    for ext in xz zst; do
        if [[ -f "${BUILDPATH}/${tarball}.${ext}" ]]; then
            log "Found existing tarball: ${tarball}.${ext}, validating..."
            if validate_tarball "${BUILDPATH}/${tarball}.${ext}" "$ext"; then
                tar_ext="${ext}"
                log "Existing tarball validated successfully"
                break
            else
                log "Existing tarball failed validation, will re-download" "WARN"
                rm -f "${BUILDPATH}/${tarball}.${ext}"
            fi
        fi
    done

    # If no tarball was found locally, attempt to download it
    if [[ -z "$tar_ext" ]]; then
        for ext in xz zst; do
            local full_url="${base_url}/${tarball}.${ext}"
            log "Attempting download: $full_url"
            if curl --max-time 300 -fL ${CURL_OPTS:- -sL} -o "${BUILDPATH}/${tarball}.${ext}" "$full_url"; then
                log "Download completed, validating tarball..."
                if validate_tarball "${BUILDPATH}/${tarball}.${ext}" "$ext"; then
                    tar_ext="${ext}"
                    log "Successfully validated: ${tarball}.${tar_ext}"
                    break
                else
                    log "Validation failed for ${tarball}.${ext}, trying next format..." "WARN"
                    rm -f "${BUILDPATH}/${tarball}.${ext}"
                fi
            fi
        done
    fi

    # Abort if we could not get the tarball
    if [[ -z "$tar_ext" ]]; then
        fatal "Could not fetch kernel sources for ${KERNEL_VERSION} (tried .xz and .zst formats)"
    fi

    # Always clean the source directory to avoid using a patched or stale set of sources
    if [[ -d "$srcdir" ]]; then
        log "Removing existing source directory $srcdir to ensure a clean extraction."
        rm -rf "$srcdir"
    fi

    # Extract the tarball, with a retry mechanism for corruption.
    log "Extracting ${tarball}.${tar_ext} to ${BUILDPATH}"
    local extract_failed=false
    case "$tar_ext" in
        xz)  tar -xf "${BUILDPATH}/${tarball}.xz" -C "$BUILDPATH" || extract_failed=true ;;
        zst) tar --zstd -xf "${BUILDPATH}/${tarball}.zst" -C "$BUILDPATH" || extract_failed=true ;;
    esac

    if [[ "$extract_failed" == true ]]; then
        log "Extraction failed. Assuming tarball is corrupt." "WARN"
        log "Removing corrupt tarball and attempting to re-download..."
        rm -f "${BUILDPATH}/${tarball}.${tar_ext}"

        # Re-download
        local new_tar_ext=""
        for ext in xz zst; do
            local full_url="${base_url}/${tarball}.${ext}"
            log "Retrying download after corruption: $full_url"
            if curl --max-time 300 -fLs ${CURL_OPTS:- -sL} -o "${BUILDPATH}/${tarball}.${ext}" "$full_url"; then
                log "Re-download completed, validating tarball..."
                if validate_tarball "${BUILDPATH}/${tarball}.${ext}" "$ext"; then
                    new_tar_ext="${ext}"
                    log "Successfully re-downloaded and validated: ${tarball}.${new_tar_ext}"
                    break
                else
                    log "Validation failed for re-downloaded ${tarball}.${ext}, trying next format..." "WARN"
                    rm -f "${BUILDPATH}/${tarball}.${ext}"
                fi
            fi
        done

        if [[ -z "$new_tar_ext" ]]; then
            fatal "Could not re-fetch kernel sources for ${KERNEL_VERSION}"
        fi

        # Re-extract
        log "Re-attempting extraction with new tarball..."
        case "$new_tar_ext" in
            xz)  tar -xf "${BUILDPATH}/${tarball}.xz" -C "$BUILDPATH" || fatal "Extraction failed again after re-download." ;;
            zst) tar --zstd -xf "${BUILDPATH}/${tarball}.zst" -C "$BUILDPATH" || fatal "Extraction failed again after re-download." ;;
        esac
    fi

    export SOURCEDIR="$srcdir"
}

##
# Diffs the final .config against the baseline and writes a raw diff and an
# enriched Markdown summary (used for the GitHub release notes), per version.
##
config_diff() {
    local baseline active="${SOURCEDIR}/.config"
    baseline=$(baseline_config)
    if [[ -z "$baseline" ]]; then
        log "No baseline config for '$(flavor)' (${ARCH}); skipping config diff." "WARN"
        return 0
    fi
    [[ -f "$active" ]] || fatal "Missing active kernel config: $active"
    [[ -x "${SOURCEDIR}/scripts/diffconfig" ]] || fatal "diffconfig not found at ${SOURCEDIR}/scripts/diffconfig"

    # Compare with the signing key path reset, as archive_config stores it.
    local normalized
    normalized=$(mktemp)
    cp "$active" "$normalized"
    "${SOURCEDIR}/scripts/config" --file "$normalized" --set-str MODULE_SIG_KEY "$THROWAWAY_KEY"

    local base
    base="${RELEASEDIR}/config_changes-$(flavor)-${KERNEL_VERSION}"
    "${SOURCEDIR}/scripts/diffconfig" "$baseline" "$normalized" > "${base}.diff"
    rm -f "$normalized"
    log "Config changes stored at ${base}.diff"

    local error_log
    if ! error_log=$(enrich_diff_markdown "${base}.diff" 2>&1 > "${base}-enriched.md"); then
        log "Enriching the config diff failed; falling back to the raw diff. ${error_log}" "WARN"
        {
            echo "### Configuration Changes Analysis"
            echo ""
            echo "> **Warning:** Automatic analysis of config changes failed. The raw diff is provided below."
            echo '```diff'
            cat "${base}.diff"
            echo '```'
        } > "${base}-enriched.md"
    fi
}

# --- Source tree ---

##
# Fetches the sources, copies the baseline config, applies signing/toolchain/RT
# settings and runs olddefconfig.
##
prepare_source_tree() {
    fetch_sources

    local config_source
    config_source=$(baseline_config)
    if [[ -z "$config_source" ]]; then
        fatal "No baseline config for flavor '$(flavor)' and arch '${ARCH}' in ${CONFIGDIR}"
    fi
    log "Copying baseline configuration from $config_source"
    cp "$config_source" "${SOURCEDIR}/.config"

    setup_signing
    apply_llvm_tweaks
    apply_rt_tweaks
    configure_kernel
}

configure_kernel() {
    log "Running olddefconfig with: $(make_args | tr '\n' ' ')"
    kmake olddefconfig
}

##
# Module signing with the stable key from $KEYS_DIR (shared by all build machines).
# Without it, the kernel's per-build throwaway key is used and the build is
# recorded as unsigned, which upload/publish refuse.
##
setup_signing() {
    local cfg="${SOURCEDIR}/scripts/config"
    pushd "$SOURCEDIR" >/dev/null || fatal "Cannot enter $SOURCEDIR"

    # Debian's trusted/revocation key lists point at files we don't have.
    "$cfg" --disable SYSTEM_TRUSTED_KEYS --set-str SYSTEM_TRUSTED_KEYS "" \
           --disable SYSTEM_REVOCATION_KEYS --set-str SYSTEM_REVOCATION_KEYS "" \
        || fatal "Failed to clear trusted/revocation key lists"

    "$cfg" --enable MODULE_SIG --enable MODULE_SIG_ALL \
           --disable MODULE_SIG_SHA256 --enable MODULE_SIG_SHA512 \
        || fatal "Failed to enable module signing"

    if [[ -r "$SIGNING_KEY" && -r "$SIGNING_CERT" ]]; then
        "$cfg" --set-str MODULE_SIG_KEY "$SIGNING_KEY" || fatal "Failed to set MODULE_SIG_KEY"
        SIGNED="yes"
        log "Signing modules and kernel image with the stable key in ${KEYS_DIR}" "INFO"
    else
        "$cfg" --set-str MODULE_SIG_KEY "$THROWAWAY_KEY" || fatal "Failed to set MODULE_SIG_KEY"
        SIGNED="no"
        log "No signing key in ${KEYS_DIR} (run 'make keygen' or copy keys/ from another machine). Using a throwaway key; this build cannot be uploaded or published." "WARN"
    fi
    popd >/dev/null
}

apply_llvm_tweaks() {
    [[ "$USE_LTO" == true ]] || return 0
    log "Enabling ThinLTO"
    "${SOURCEDIR}/scripts/config" --file "${SOURCEDIR}/.config" \
        --enable LTO_CLANG --enable LTO_CLANG_THIN --disable LTO_NONE
}

apply_rt_tweaks() {
    [[ "$USE_RT" == true ]] || return 0
    log "Applying real-time (PREEMPT_RT) config tweaks"
    "${SOURCEDIR}/scripts/config" --file "${SOURCEDIR}/.config" \
        --enable EXPERT --enable PREEMPT_RT --disable PREEMPT_VOLUNTARY --disable PREEMPT_NONE
}

run_menuconfig() {
    [[ -t 0 ]] || fatal "menuconfig needs an interactive terminal"
    ensure_build_version
    prepare_source_tree
    log "Starting menuconfig; save when done."
    kmake menuconfig
    archive_config
    log "Menuconfig complete. Build with: make $(flavor)" "INFO"
}

apply_patches() {
    [[ "$ADD_PATCHES" == true ]] || return 0
    [[ -d "$PATCHDIR" ]] || fatal "Patch directory does not exist: $PATCHDIR"

    shopt -s nullglob
    local patches=("$PATCHDIR"/*.patch) patch
    shopt -u nullglob
    if [[ ${#patches[@]} -eq 0 ]]; then
        log "No patches to apply in $PATCHDIR"
        return 0
    fi

    pushd "$SOURCEDIR" >/dev/null || fatal "Cannot enter $SOURCEDIR"
    for patch in "${patches[@]}"; do
        if patch --dry-run -N -p1 < "$patch" >/dev/null 2>&1; then
            log "Applying patch: $patch"
            patch -N -p1 < "$patch" || fatal "Failed to apply patch: $patch"
        else
            log "Patch $patch is already applied or does not apply; skipping." "WARN"
        fi
    done
    popd >/dev/null
}

# --- Build and packaging ---

##
# Builds the kernel and modules, then the Debian packages (bindeb-pkg).
##
build_kernel() {
    [[ -d "${SOURCEDIR:-}" ]] || fatal "Source directory does not exist: ${SOURCEDIR:-unset}"

    # Package metadata: maintainer from config.json instead of root@<container id>.
    if [[ "$MAINTAINER" =~ ^(.*[^[:space:]])[[:space:]]*\<(.+@.+)\>$ ]]; then
        export DEBFULLNAME="${BASH_REMATCH[1]}"
        export DEBEMAIL="${BASH_REMATCH[2]}"
    fi
    # Same uname -v on every build machine.
    export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-$DEFAULT_SUFFIX}"
    export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-kernel-deb}"

    log "Building kernel with $(nproc) jobs: $(make_args | tr '\n' ' ')" "INFO"
    kmake || fatal "Kernel build failed"

    log "Packaging kernel with bindeb-pkg..."
    kmake bindeb-pkg || fatal "Kernel packaging failed"
}

##
# Signs vmlinuz inside the linux-image .deb for Secure Boot (sbsign), verifies
# it and repacks the package. The modules were already signed by the build.
##
sign_image_deb() {
    if [[ "$SIGNED" != "yes" ]]; then
        log "Unsigned build: skipping Secure Boot signing of the kernel image." "WARN"
        return 0
    fi
    command -v sbsign >/dev/null || fatal "sbsign not found (sbsigntool missing from the image)"

    local deb tmp img rel
    local found=0
    while IFS= read -r -d '' deb; do
        found=1
        tmp=$(mktemp -d)
        dpkg-deb -R "$deb" "$tmp" || fatal "Failed to unpack $deb"
        for img in "$tmp"/boot/vmlinuz-*; do
            [[ -f "$img" ]] || fatal "No vmlinuz found in $deb"
            sbsign --key "$SIGNING_KEY" --cert "$SIGNING_CERT" --output "${img}.signed" "$img" \
                || fatal "sbsign failed for $(basename "$img")"
            mv -f "${img}.signed" "$img"
            sbverify --cert "$SIGNING_CERT" "$img" >/dev/null || fatal "sbverify failed for $(basename "$img")"
            # Keep DEBIAN/md5sums in step with the signed image.
            if [[ -f "$tmp/DEBIAN/md5sums" ]]; then
                rel="${img#"$tmp"/}"
                awk -v f="$rel" -v sum="$(md5sum "$img" | cut -d' ' -f1)" \
                    '$2 == f { $1 = sum } { print $1 "  " $2 }' "$tmp/DEBIAN/md5sums" > "$tmp/md5sums.new"
                mv -f "$tmp/md5sums.new" "$tmp/DEBIAN/md5sums"
            fi
            log "Signed $(basename "$img") for Secure Boot" "INFO"
        done
        dpkg-deb --root-owner-group -b "$tmp" "$deb" >/dev/null || fatal "Failed to repack $deb"
        rm -rf "$tmp"
    done < <(find "$BUILDPATH" -maxdepth 1 -type f -name 'linux-image-*.deb' ! -name '*-dbg_*' -print0)
    [[ $found -eq 1 ]] || fatal "No linux-image package found in $BUILDPATH"
}

##
# Builds the meta-package (vanilla-kernel / vm-kernel / rt-kernel) that depends
# on the image and headers, and announces that a reboot is needed.
##
metapackage() {
    local version="$KERNEL_VERSION"
    [[ "$version" =~ ^[0-9]+\.[0-9]+$ ]] && version="${version}.0"

    local package_name
    package_name="$(flavor)-kernel"
    local localversion=""
    [[ "$USE_RT" == true ]] && localversion="-rt"
    [[ "$USE_RT" != true && "$USE_VM" == true ]] && localversion="-vm"
    localversion+="-$(suffix)"
    local kernelrelease="${version}${localversion}"
    local arch
    arch=$(deb_arch)

    local pkg_dir="${BUILDPATH}/${package_name}"
    mkdir -p "$pkg_dir"

    # Debian/Ubuntu reboot convention: /run/reboot-required (+ .pkgs), read by
    # unattended-upgrades (Automatic-Reboot), motd and update-notifier.
    cat > "${pkg_dir}/postinst" <<POSTINST
#!/bin/sh
set -e
if [ "\$1" = "configure" ] && [ -d /run ]; then
    if [ -x /usr/share/update-notifier/notify-reboot-required ]; then
        DPKG_MAINTSCRIPT_PACKAGE=linux-image-${kernelrelease} /usr/share/update-notifier/notify-reboot-required || true
    else
        echo "*** System restart required ***" > /run/reboot-required
        grep -qsx "linux-image-${kernelrelease}" /run/reboot-required.pkgs || \\
            echo "linux-image-${kernelrelease}" >> /run/reboot-required.pkgs
    fi
    echo "A new kernel (${kernelrelease}) was installed. Please reboot your system."
fi
exit 0
POSTINST

    cat > "${pkg_dir}/${package_name}.cfg" <<EOF
Section: kernel
Priority: optional
Homepage: ${HOMEPAGE:-https://github.com/ToeiRei/kernel-deb}
Package: ${package_name}
Version: ${kernelrelease}
Maintainer: ${MAINTAINER:-Kernel Builder <kernel@localhost>}
Depends: linux-image-${kernelrelease}, linux-headers-${kernelrelease}, linux-libc-dev
Provides: kernel-image
Replaces: kernel-image
Conflicts: kernel-image
Architecture: ${arch}
Postinst: postinst
Description: Meta-package for the ${package_name} (Linux ${version})
 Installs linux-image-${kernelrelease} and its headers.
EOF

    log "Building meta-package ${package_name} ${kernelrelease}"
    (cd "$pkg_dir" && equivs-build --arch "$arch" "${package_name}.cfg") \
        || fatal "equivs-build failed for ${package_name}"

    dpkg-deb -I "$pkg_dir"/${package_name}_*.deb postinst >/dev/null 2>&1 \
        || fatal "Meta-package ${package_name} was built without its postinst"
}

# Non-debug .debs for the current arch, NUL-separated.
find_debs() {
    local dir="$1" arch
    arch=$(deb_arch)
    find "$dir" -maxdepth 2 -type f \( -name "*_${arch}.deb" -o -name "*_all.deb" \) \
        ! -name '*-dbg_*' ! -name '*dbgsym*' -print0
}

##
# Zips the packages of this build into the release directory, with a checksum.
##
package_kernel() {
    local debs=()
    mapfile -d '' -t debs < <(find_debs "$BUILDPATH")
    [[ ${#debs[@]} -gt 0 ]] || fatal "No .deb packages found in $BUILDPATH"

    local zipname
    zipname="$(flavor)-kernel_${KERNEL_VERSION}_$(deb_arch)_$(suffix).zip"
    rm -f "$RELEASEDIR/$zipname" "$RELEASEDIR/$zipname.sha256sum"
    zip -j "$RELEASEDIR/$zipname" "${debs[@]}" || fatal "Zip packaging failed"
    (cd "$RELEASEDIR" && sha256sum "$zipname" > "$zipname.sha256sum") || fatal "Checksum generation failed"
    log "Packaged ${#debs[@]} packages into $zipname" "INFO"
}

##
# Debian source package (3.0 quilt), zipped for the GitHub release.
##
generate_source_package() {
    local package_name
    package_name="$(flavor)-kernel"
    local srcdir_name orig_dirname
    srcdir_name="$(basename "$SOURCEDIR")"
    orig_dirname="${package_name}-${KERNEL_VERSION}"

    pushd "$SOURCEDIR/.." >/dev/null || fatal "Failed to enter source parent dir"

    # Stale files from failed runs make dpkg-source crash.
    rm -f "${package_name}_${KERNEL_VERSION}"*.orig.tar.* "${package_name}_${KERNEL_VERSION}"*.dsc \
          "${package_name}_${KERNEL_VERSION}"*.debian.tar.* "${package_name}_${KERNEL_VERSION}"*.tar.xz

    log "Creating upstream tarball..."
    tar --transform "s|^${srcdir_name}|${orig_dirname}|" -czf "${package_name}_${KERNEL_VERSION}.orig.tar.gz" "$srcdir_name" \
        || fatal "Failed to create orig tarball"

    pushd "$srcdir_name" >/dev/null || fatal "Failed to enter source dir"
    mkdir -p debian/source
    cat > debian/control <<EOF
Source: ${package_name}
Section: kernel
Priority: optional
Maintainer: ${MAINTAINER:-Kernel Builder <kernel@localhost>}
Build-Depends: debhelper-compat (= 13), bc, flex, bison, libssl-dev
Standards-Version: 4.6.2

Package: ${package_name}
Architecture: any
Description: Custom built Linux kernel ${KERNEL_VERSION}-$(suffix)
 Built using a mildly cursed Bash script
EOF
    echo "3.0 (quilt)" > debian/source/format
    cat > debian/changelog <<EOF
${package_name} (${KERNEL_VERSION}-$(suffix)) unstable; urgency=low

  * Upstream Linux ${KERNEL_VERSION} with the kernel-deb $(flavor) configuration

 -- ${MAINTAINER:-Kernel Builder <kernel@localhost>}  $(date -R)
EOF

    log "Building source package..."
    dpkg-source -b . || fatal "dpkg-source failed"

    local archive_name
    archive_name="${package_name}_${KERNEL_VERSION}_$(suffix)_source.zip"
    rm -f "$RELEASEDIR/$archive_name" "$RELEASEDIR/$archive_name.sha256sum"
    zip -j "$RELEASEDIR/$archive_name" ../"${package_name}_${KERNEL_VERSION}"* || fatal "Zip packaging failed"
    (cd "$RELEASEDIR" && sha256sum "$archive_name" > "$archive_name.sha256sum") || fatal "Checksum generation failed"
    rm -f ../"${package_name}_${KERNEL_VERSION}"*.dsc ../"${package_name}_${KERNEL_VERSION}"*.tar.*
    rm -rf debian

    popd >/dev/null
    popd >/dev/null
    log "Source package archive created: $archive_name"
}

##
# Writes the final .config back to the config directory (the git repo) with
# machine-specific settings reset, so the configs stay the same on every machine.
##
archive_config() {
    local target
    target="${CONFIGDIR}/$(flavor)-${ARCH}.config"
    log "Archiving .config to ${target}"
    if cp "${SOURCEDIR}/.config" "$target"; then
        "${SOURCEDIR}/scripts/config" --file "$target" --set-str MODULE_SIG_KEY "$THROWAWAY_KEY"
    else
        log "Failed to archive .config to ${target}" "WARN"
    fi
}

ccache_hit_rate() {
    command -v ccache >/dev/null || { echo ""; return 0; }
    ccache --print-stats 2>/dev/null | awk -F'\t' '
        $1 == "direct_cache_hit" || $1 == "preprocessed_cache_hit" { hit += $2 }
        $1 == "cache_miss" { miss += $2 }
        END { if (hit + miss > 0) printf "%d", hit * 100 / (hit + miss) }'
}

##
# Records what was built, for 'make upload/publish' (version) and buildtime (stats).
##
write_build_record() {
    local record
    record="${RELEASEDIR}/.last-build-$(flavor)-${ARCH}"
    {
        echo "version=${KERNEL_VERSION}"
        echo "flavor=$(flavor)"
        echo "arch=${ARCH}"
        echo "signed=${SIGNED}"
        echo "compiler=$([[ "$USE_LLVM" == true ]] && echo "clang${LLVM_VERSION:+-$LLVM_VERSION}" || echo gcc)"
        echo "ccache_hit=$(ccache_hit_rate)"
        echo "finished=$(date +%s)"
    } > "$record"
    echo "$KERNEL_VERSION" > "${RELEASEDIR}/.last-version"
    log "Build record written to $record" "INFO"
}

# --- Upload and publish (work from the release zips) ---

# Zips (binary, not source) of a built version.
release_zips() {
    find "$RELEASEDIR" -maxdepth 1 -type f -name "*-kernel_${KERNEL_VERSION}_$(deb_arch)_*.zip" -print0
}

##
# Checks that the debs in a directory carry the stable signature: vmlinuz via
# sbverify, modules via their signer. Returns non-zero with a log message if not.
##
verify_signed_debs() {
    local dir="$1" deb tmp ok=0 expected_signer signer ko
    if [[ ! -r "$SIGNING_CERT" ]]; then
        log "No signing certificate at $SIGNING_CERT; cannot verify signatures." "ERROR"
        return 1
    fi
    expected_signer=$(openssl x509 -in "$SIGNING_CERT" -noout -subject -nameopt multiline | awk -F' = ' '/commonName/ {print $2}')

    while IFS= read -r -d '' deb; do
        tmp=$(mktemp -d)
        dpkg-deb -x "$deb" "$tmp"
        local img
        for img in "$tmp"/boot/vmlinuz-*; do
            if ! sbverify --cert "$SIGNING_CERT" "$img" >/dev/null 2>&1; then
                log "$(basename "$deb"): kernel image is not signed with the stable key" "ERROR"
                rm -rf "$tmp"; return 1
            fi
        done
        ko=$(find "$tmp/lib/modules" "$tmp/usr/lib/modules" -name '*.ko*' -print -quit 2>/dev/null || true)
        if [[ -n "$ko" ]]; then
            signer=$(modinfo -F signer "$ko" 2>/dev/null || true)
            if [[ "$signer" != "$expected_signer" ]]; then
                log "$(basename "$deb"): modules signed by '${signer:-nobody}', expected '${expected_signer}'" "ERROR"
                rm -rf "$tmp"; return 1
            fi
        fi
        rm -rf "$tmp"
        ok=1
    done < <(find "$dir" -maxdepth 1 -type f -name 'linux-image-*.deb' ! -name '*-dbg_*' -print0)

    [[ $ok -eq 1 ]] || { log "No linux-image package found to verify" "ERROR"; return 1; }
    return 0
}

# Unpacks every release zip of the version into $1 and verifies the signatures.
stage_release_debs() {
    local stage="$1" zips=() zip
    mapfile -d '' -t zips < <(release_zips)
    [[ ${#zips[@]} -gt 0 ]] || fatal "No release zips for ${KERNEL_VERSION} ($(deb_arch)) in $RELEASEDIR"

    local sub
    for zip in "${zips[@]}"; do
        sub="$stage/$(basename "$zip" .zip)"
        mkdir -p "$sub"
        unzip -q -o "$zip" -d "$sub" || fatal "Failed to unzip $zip"
        if ! verify_signed_debs "$sub"; then
            if [[ "$ALLOW_UNSIGNED" == true ]]; then
                log "$(basename "$zip") is not signed with the stable key; continuing (--allow-unsigned)." "WARN"
            else
                fatal "$(basename "$zip") is not signed with the stable key. Rebuild with the key in place, or pass --allow-unsigned."
            fi
        else
            log "$(basename "$zip"): signatures verified" "INFO"
        fi
    done
}

pkgcloud_push() {
    local repo="$1" pkg="$2" attempt output
    for attempt in 1 2 3; do
        if output=$(package_cloud push "$repo" "$pkg" 2>&1); then
            log "Uploaded $(basename "$pkg") to $repo"
            return 0
        fi
        # packagecloud: "filename: '<name>' has already been taken" (already uploaded)
        if [[ "${output,,}" == *"has already been taken"* ]]; then
            log "$(basename "$pkg") already exists in $repo; skipping." "INFO"
            return 0
        fi
        log "Attempt $attempt to push $(basename "$pkg") to $repo failed: $output" "WARN"
        sleep 2
    done
    log "Failed to upload $(basename "$pkg") to $repo after 3 attempts." "ERROR"
    return 1
}

upload_release() {
    resolve_built_version
    command -v package_cloud >/dev/null || fatal "package_cloud not found"
    [[ -n "$PACKAGECLOUD_DEB" ]] || fatal "packagecloud_deb is not set in config.json"
    if [[ "$UPLOAD_NEXUS" == true ]]; then
        [[ -n "$NEXUS_USER" && -n "$NEXUS_PW" && -n "$NEXUS_REPO" ]] || fatal "Nexus credentials or repo not configured"
    fi

    local stage failed=0 pkg repo
    stage=$(mktemp -d)
    stage_release_debs "$stage"

    local found=() debs=() name
    local -A seen=()
    mapfile -d '' -t found < <(find_debs "$stage" | sort -z)
    # Some packages (linux-libc-dev) are built by every flavor under the same
    # name; the repo takes one file per name, so upload each name once.
    for pkg in "${found[@]}"; do
        name=$(basename "$pkg")
        if [[ -n "${seen[$name]:-}" ]]; then
            log "${name} is in more than one flavor's zip; uploading it once." "INFO"
            continue
        fi
        seen[$name]=1
        debs+=("$pkg")
    done
    log "Uploading ${#debs[@]} packages for ${KERNEL_VERSION}" "INFO"

    for pkg in "${debs[@]}"; do
        for repo in "$PACKAGECLOUD_DEB" ${PACKAGECLOUD_DEB2:+"$PACKAGECLOUD_DEB2"}; do
            pkgcloud_push "$repo" "$pkg" || failed=1
        done
        if [[ "$UPLOAD_NEXUS" == true ]]; then
            # Nexus apt repositories take a multipart upload of the .deb.
            curl --max-time 120 -fsS -u "${NEXUS_USER}:${NEXUS_PW}" \
                -H "Content-Type: multipart/form-data" --data-binary "@${pkg}" "$NEXUS_REPO" >/dev/null \
                && log "Uploaded $(basename "$pkg") to Nexus" \
                || { log "Failed to upload $(basename "$pkg") to Nexus" "ERROR"; failed=1; }
        fi
    done
    rm -rf "$stage"
    [[ $failed -eq 0 ]] || fatal "Some uploads failed (see above)"
    log "Upload of ${KERNEL_VERSION} complete." "INFO"
}

##
# Commits the refreshed configs, tags the version and creates (or updates)
# the GitHub release with the zips, checksums and the public signing cert.
##
publish_release() {
    resolve_built_version
    command -v gh >/dev/null || fatal "GitHub CLI (gh) is required for publishing"
    [[ -n "$GH_TOKEN" ]] || fatal "gh_token is not set in config.json"
    [[ "$MAINTAINER" =~ \<.+@.+\> ]] || fatal "Invalid maintainer '$MAINTAINER' (expected 'Name <email>')"

    local version="$KERNEL_VERSION" stage
    stage=$(mktemp -d)
    stage_release_debs "$stage"
    rm -rf "$stage"

    pushd "$GITREPO" >/dev/null || fatal "Cannot enter the git repo at $GITREPO"
    git config --global --add safe.directory "$GITREPO"
    export GH_TOKEN
    gh auth status >/dev/null 2>&1 || fatal "GitHub authentication failed"
    gh auth setup-git || fatal "gh auth setup-git failed"
    git config --global user.name "${MAINTAINER%% <*}"
    local email="${MAINTAINER##*<}"
    git config --global user.email "${email%>}"

    # Only the configs (and the public cert); anything else that happens to be
    # staged stays staged and out of the release commit.
    local paths=(kernel-configs/)
    [[ -f "$PUBLIC_CERT" ]] && paths+=("$PUBLIC_CERT")
    git add -- "${paths[@]}"
    if git diff --cached --quiet -- "${paths[@]}"; then
        log "No config changes to commit"
    else
        git commit -m "$version" -- "${paths[@]}" || fatal "git commit failed"
    fi
    if git rev-parse -q --verify "refs/tags/$version" >/dev/null; then
        log "Tag '$version' already exists." "WARN"
    else
        git tag "$version"
    fi
    git push || fatal "git push failed"
    git push origin "refs/tags/$version" || fatal "Pushing tag $version failed"

    local notes="$stage.md" variant f
    {
        echo "Kernel release: $version"
        echo ""
        echo "Includes linux-image, linux-headers and linux-libc-dev, plus a meta-package per variant."
        echo ""
        echo "Variants:"
        [[ -f "${RELEASEDIR}/config_changes-vanilla-${version}-enriched.md" ]] && echo "- vanilla-kernel: full Debian-based config"
        [[ -f "${RELEASEDIR}/config_changes-vm-${version}-enriched.md" ]] && echo "- vm-kernel: minimal driver footprint for virtual machines"
        [[ -f "${RELEASEDIR}/config_changes-rt-${version}-enriched.md" ]] && echo "- rt-kernel: real-time configuration"
        echo ""
        echo "Kernel image and modules are signed with the kernel-deb key; for Secure Boot, enroll \`$(basename "$PUBLIC_CERT")\` with mokutil (see README)."
        echo "Key fingerprint (SHA-256): \`$(openssl x509 -in "$SIGNING_CERT" -noout -fingerprint -sha256 | cut -d= -f2)\`"
        echo "Source code is included as a ZIP archive (quilt format)."
        echo "Built with a mildly cursed Bash script."
        for variant in vanilla vm rt; do
            f="${RELEASEDIR}/config_changes-${variant}-${version}-enriched.md"
            if [[ -s "$f" ]]; then
                echo ""
                echo "## ${variant} configuration changes"
                echo ""
                cat "$f"
            fi
        done
    } > "$notes"

    local assets=()
    mapfile -d '' -t assets < <(find "$RELEASEDIR" -maxdepth 1 -type f \( -name "*_${version}_*.zip" -o -name "*_${version}_*.zip.sha256sum" \) -print0)
    [[ ${#assets[@]} -gt 0 ]] || fatal "No release assets for $version in $RELEASEDIR"
    if [[ -f "$PUBLIC_CERT" ]]; then
        assets+=("$GITREPO/$PUBLIC_CERT")
    else
        log "Public certificate $PUBLIC_CERT not found in the repo; not attaching it." "WARN"
    fi

    if gh release view "$version" >/dev/null 2>&1; then
        log "Release $version exists; replacing its assets." "INFO"
        gh release upload "$version" "${assets[@]}" --clobber || fatal "Asset upload failed"
    else
        gh release create "$version" -t "Kernel release: $version" -F "$notes" "${assets[@]}" \
            || fatal "Creating the GitHub release failed"
    fi
    rm -f "$notes"
    popd >/dev/null
    log "Release $version published to GitHub." "INFO"
    # The release is already out, so a problem here must not fail the publish.
    trigger_site_deploy || log "The website updates with its nightly check instead." "INFO"
}

##
# Starts the website's deploy workflow (Forgejo) so the new release shows up right away.
# Returns non-zero with a log message if it could not.
##
trigger_site_deploy() {
    if [[ -z "$SITE_DISPATCH_URL" || -z "$SITE_DISPATCH_TOKEN" ]]; then
        log "site_dispatch_url or site_dispatch_token is not set in config.json; not starting the website deploy." "INFO"
        return 1
    fi
    # The token goes in through a file descriptor, so it does not show up in the process list.
    local status
    status=$(curl --max-time 30 -sS -o /dev/null -w '%{http_code}' -X POST \
        -H @<(printf 'Authorization: token %s\n' "$SITE_DISPATCH_TOKEN") \
        -H "Content-Type: application/json" -d '{"ref":"main"}' "$SITE_DISPATCH_URL") || true
    if [[ "$status" == 2?? ]]; then
        log "Website deploy started." "INFO"
    else
        log "Could not start the website deploy (HTTP ${status:-none})." "WARN"
        return 1
    fi
}

# --- Cleanup ---

cleanup_artifacts() {
    log "Cleaning up build artifacts..."
    [[ -n "${BUILDPATH:-}" && -d "$BUILDPATH" && "$BUILDPATH" != "/" ]] || return 0

    find "$BUILDPATH" -maxdepth 1 -type f \( -name '*.deb' -o -name '*.buildinfo' -o -name '*.changes' \
        -o -name '*.dsc' -o -name '*.orig.tar.*' -o -name '*.debian.tar.*' \) -delete 2>/dev/null || true
    find "$BUILDPATH" -mindepth 1 -maxdepth 1 -type d \( -name 'linux-*' -o -name '*-kernel' \) \
        -exec rm -rf {} + 2>/dev/null || true
    log "Cleanup completed."
}

##
# Deletes all but the newest $PRUNE_KEEP versions from the release and build dirs.
##
prune_releases() {
    local versions=() v
    mapfile -t versions < <(find "$RELEASEDIR" -maxdepth 1 -type f -name '*-kernel_*.zip' -printf '%f\n' \
        | sed -E 's/^[a-z0-9]+-kernel_([0-9][^_]*)_.*/\1/' | sort -uV)
    local count=${#versions[@]}
    if (( count <= PRUNE_KEEP )); then
        log "Only ${count} version(s) present; nothing to prune." "INFO"
        return 0
    fi
    for v in "${versions[@]:0:count-PRUNE_KEEP}"; do
        log "Pruning ${v}" "INFO"
        find "$RELEASEDIR" -maxdepth 1 -type f \( -name "*_${v}_*" -o -name "config_changes-*-${v}.diff" \
            -o -name "config_changes-*-${v}-enriched.md" \) -print -delete
        find "$BUILDPATH" -maxdepth 1 -type f -name "linux-${v}.tar.*" -print -delete
    done
    # Diffs from before they carried a version in their name
    find "$RELEASEDIR" -maxdepth 1 -type f -regextype posix-extended \
        -regex '.*/config_changes-[a-z]+(-enriched)?\.(diff|md)' -print -delete
    log "Kept: ${versions[*]:count-PRUNE_KEEP}" "INFO"
}

log_environment() {
    local compiler
    if [[ "$USE_LLVM" == true ]]; then
        compiler=$("clang${LLVM_VERSION:+-$LLVM_VERSION}" --version 2>/dev/null | head -n1 || echo "clang not found")
    else
        compiler=$("${CROSS_COMPILE}gcc" --version 2>/dev/null | head -n1 || echo "gcc not found")
    fi
    log "Build environment:
Kernel: ${KERNEL_VERSION} | Flavor: $(flavor) | Arch: ${ARCH} | CPUs: $(nproc) | Mem: $(free -h | awk '/Mem:/{print $2}')
Compiler: ${compiler}
ccache: $(ccache --version 2>/dev/null | head -n1 || echo "not found") | dir: ${CCACHE_DIR:-default} | max: ${CCACHE_MAXSIZE:-default}
Options: LLVM=$USE_LLVM LTO=$USE_LTO RT=$USE_RT VM=$USE_VM PATCHES=$ADD_PATCHES" "INFO"
}

# --- Main ---

on_exit() {
    local exit_code=$?
    if [[ $exit_code -ne 0 && $exit_code -ne $EXIT_SKIPPED && "$MODE" == "build" ]]; then
        log "Build failed with exit code $exit_code. Cleaning up..." "ERROR"
        cleanup_artifacts || true
    fi
    exit $exit_code
}

##
# Asks before rebuilding a version whose release zip already exists.
# No terminal (or no answer): skip. --force: rebuild without asking.
##
confirm_rebuild() {
    local zip
    zip="$(flavor)-kernel_${KERNEL_VERSION}_$(deb_arch)_$(suffix).zip"
    [[ -f "${RELEASEDIR}/${zip}" ]] || return 0
    if [[ "$FORCE_REBUILD" == true ]]; then
        log "${zip} already exists; rebuilding anyway (--force)." "INFO"
        return 0
    fi

    local built
    built=$(date -r "${RELEASEDIR}/${zip}" '+%F %H:%M')
    cat <<EOF

  ~*~ Ho ho hold on! ~*~
  The $(flavor) kernel ${KERNEL_VERSION} is already sitting under the tree:
      ${zip}  (wrapped ${built})
  Building it again replaces that zip.

EOF
    if [[ ! -t 0 ]]; then
        log "No terminal to ask; skipping the $(flavor) ${KERNEL_VERSION} rebuild (use --force to rebuild)." "INFO"
        exit "$EXIT_SKIPPED"
    fi
    local answer=""
    read -r -t 120 -p "  Unwrap it again and rebuild? [y/N] " answer || true
    echo
    if [[ ! "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
        log "Keeping the existing $(flavor) ${KERNEL_VERSION} build. Nothing to do." "INFO"
        exit "$EXIT_SKIPPED"
    fi
    log "Rebuilding $(flavor) ${KERNEL_VERSION} as requested." "INFO"
}

run_build() {
    ensure_build_version
    confirm_rebuild
    mkdir -p "$BUILDPATH" "$RELEASEDIR"
    log_environment
    command -v ccache >/dev/null && ccache -z >/dev/null

    prepare_source_tree
    apply_patches
    generate_source_package
    build_kernel
    sign_image_deb
    metapackage
    package_kernel
    config_diff
    archive_config
    write_build_record
    cleanup_artifacts
}

main() {
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local start_time=$SECONDS
    check_required_tools
    parse_args "$@"
    parse_config
    [[ "$FORCE_GCC" == true ]] && USE_LLVM=false
    if [[ "$USE_LTO" == true && "$USE_LLVM" != true ]]; then
        fatal "--lto needs the LLVM toolchain (llvm in config.json or --llvm)"
    fi

    case "$MODE" in
        build)      run_build ;;
        upload)     upload_release ;;
        publish)    publish_release ;;
        page)       trigger_site_deploy || exit 1 ;;
        menuconfig) run_menuconfig ;;
        clean)      cleanup_artifacts ;;
        prune)      prune_releases ;;
    esac

    local elapsed=$(( SECONDS - start_time ))
    log "Done (${MODE}) in $(printf '%02d:%02d:%02d' $((elapsed / 3600)) $((elapsed % 3600 / 60)) $((elapsed % 60)))." "INFO"
}

# Only run when executed, so the functions can be sourced (test_enrich_diff.sh).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
