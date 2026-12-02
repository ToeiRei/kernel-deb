#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# --- Trap Handler for Error Cleanup ---
# Ensures cleanup happens on exit, error, interrupt, or termination
cleanup_on_error() {
    local exit_code=$?
    if [[ $exit_code -ne 0 ]]; then
        log "Build failed with exit code $exit_code. Cleaning up..." "ERROR"
        cleanup_artifacts || true
    fi
    exit $exit_code
}
trap cleanup_on_error EXIT ERR INT TERM

# --- Global Variables ---

# Path to the configuration file, assumed to be in the same directory as the script.
CONFIG_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.json"

# --- Required Tools ---
REQUIRED_TOOLS=(curl tar zip sha256sum)
# Some tools are only needed for certain steps, but check all for safety
OPTIONAL_TOOLS=(jq gh equivs-build dpkg-source package_cloud)

check_required_tools() {
    local missing=()
    for tool in "${REQUIRED_TOOLS[@]}"; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "[FATAL] Missing required tools: ${missing[*]}" >&2
        exit 1
    fi
}

check_optional_tools() {
    local missing=()
    for tool in "${OPTIONAL_TOOLS[@]}"; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "[WARN] Missing optional tools: ${missing[*]} (some features may not work)" >&2
    fi
}
# The name of the script itself, used for logging and messages.
SCRIPT_NAME="$(basename "$0")"

# --- Build Flags (initialized to default values) ---

# Set to 'true' to use the LLVM/Clang toolchain for building the kernel.
USE_LLVM=false
# Set to 'true' to build a kernel with real-time (PREEMPT_RT) patches and configuration.
USE_RT=false
# Set to 'true' to build a minimal kernel suitable for virtual machines.
USE_VM=false
# Set to 'true' to apply custom patches from the configured patch directory.
ADD_PATCHES=false
# Set to 'true' to upload the final Debian packages to a Packagecloud repository.
UPLOAD_PACKAGECLOUD=false
# Set to 'true' to upload the final Debian packages to a Nexus repository.
UPLOAD_NEXUS=false
# Set to 'true' to only perform the GitHub release step, skipping the build.
PUBLISH_ONLY=false
# Set to 'true' to perform the build and packaging steps without publishing or uploading.
DRY_RUN=false
# Set to 'true' to run an interactive 'make menuconfig' session.
MENUCONFIG=false
# Holds the target kernel version (e.g., "6.9.3"). If empty, the script auto-detects the latest.
KERNEL_VERSION=""
# URL for ntfy.sh push notifications.
NTFY_URL=""
# Set to 'true' to clean up build artifacts instead of running a build.
CLEAN_BUILD=false
# A custom suffix to append to the kernel's local version string.
SUFFIX=""

# --- Cross-Compilation Variables ---

# Target architecture for the kernel build (e.g., x86_64, arm64). Defaults to x86_64.
ARCH="${ARCH:-x86_64}"
# The prefix for the cross-compilation toolchain (e.g., 'aarch64-linux-gnu-').
# If this is empty, the script performs a native build.
CROSS_COMPILE="${CROSS_COMPILE:-}"

# --- Logging Configuration ---

# Define numerical values for log levels. Lower numbers are less severe.
declare -A LOG_LEVELS=(
    [DEBUG]=0
    [INFO]=1
    [WARN]=2
    [ERROR]=3
    [FATAL]=4
)

# Set a threshold to only send ntfy notifications for messages at or above this level.
DEFAULT_NOTIFY_LEVEL=${DEFAULT_NOTIFY_LEVEL:-2} # Default to WARN

# --- Utility Functions ---

##
# Prints a fatal error message to stderr, logs it, and exits the script with an error code.
# @param $* The error message to display.
##
fatal() {
    echo "[FATAL] $*" >&2
    log "$*" "FATAL"
    exit 1
}

##
# Logs a message to stdout and optionally sends a notification via ntfy.
# @param $1 The message to log.
# @param $2 The log level (DEBUG, INFO, WARN, ERROR). Defaults to DEBUG.
##
log() {
    local message="$1"
    local level="${2:-DEBUG}"  # Default to DEBUG if no level is provided
    local level_value=${LOG_LEVELS[$level]:-0}
    
    # Print log message to stdout with a level prefix
    echo "[$level] $message"
    
    # Only send an ntfy notification if the level meets or exceeds DEFAULT_NOTIFY_LEVEL
    if [[ -n "$NTFY_URL" && $level_value -ge $DEFAULT_NOTIFY_LEVEL ]]; then
        curl --max-time 10 -sL -H "Title: ${SCRIPT_NAME:-Script}" -d "$message" "$NTFY_URL" >/dev/null || true
    fi
}

# --- Core Functions ---

##
# Loads configuration settings from 'config.json'.
# If the file doesn't exist, it falls back to using environment variables,
# which is useful for CI/CD environments.
##
parse_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        command -v jq >/dev/null || fatal "jq is required but not found in PATH (needed for config.json parsing)"
        # Validate JSON syntax before parsing
        if ! jq empty "$CONFIG_FILE" 2>/dev/null; then
            fatal "Invalid JSON in $CONFIG_FILE"
        fi
        BUILDPATH=$(jq -r '.buildpath // empty' "$CONFIG_FILE")
        CONFIGDIR=$(jq -r '.configdir // empty' "$CONFIG_FILE")
        RELEASEDIR=$(jq -r '.releasedir // empty' "$CONFIG_FILE")
        PATCHDIR=$(jq -r '.patchdir // empty' "$CONFIG_FILE")
        CCOPTS=$(jq -r '.ccopts // empty' "$CONFIG_FILE")
        HOMEPAGE=$(jq -r '.homepage // empty' "$CONFIG_FILE")
        MAINTAINER=$(jq -r '.maintainer // empty' "$CONFIG_FILE")
        CURL_OPTS=$(jq -r '.curl_opts // "-sL"' "$CONFIG_FILE")
        PACKAGECLOUD_DEB=$(jq -r '.packagecloud_deb // empty' "$CONFIG_FILE")
        PACKAGECLOUD_DEB2=$(jq -r '.packagecloud_deb2 // empty' "$CONFIG_FILE")
        NEXUS_USER=$(jq -r '.nexus_user // empty' "$CONFIG_FILE")
        NEXUS_PW=$(jq -r '.nexus_pass // empty' "$CONFIG_FILE")
        NEXUS_REPO=$(jq -r '.nexus_repo // empty' "$CONFIG_FILE")
        NTFY_URL=$(jq -r '.ntfy_url // empty' "$CONFIG_FILE")
        LLVM=$(jq -r '.llvm // false' "$CONFIG_FILE")
        LD=$(jq -r '.ld // empty' "$CONFIG_FILE")
        GH_TOKEN=$(jq -r '.gh_token // empty' "$CONFIG_FILE")
    else
        echo "[WARN] $CONFIG_FILE not found, using environment variables (CI mode)"

        BUILDPATH="${BUILDPATH:-/build}"
        CONFIGDIR="${CONFIGDIR:-/config}"
        RELEASEDIR="${RELEASEDIR:-/release}"
        PATCHDIR="${PATCHDIR:-/patches}"
        CCOPTS="${CCOPTS:-}"
        HOMEPAGE="${HOMEPAGE:-https://example.com}"
        MAINTAINER="${MAINTAINER:-GitHub Actions <gh@actions.local>}"
        CURL_OPTS="${CURL_OPTS:--sL}"
        PACKAGECLOUD_DEB="${PACKAGECLOUD_DEB:-}"
        PACKAGECLOUD_DEB2="${PACKAGECLOUD_DEB2:-}"
        NEXUS_USER="${NEXUS_USER:-}"
        NEXUS_PW="${NEXUS_PW:-}"
        NEXUS_REPO="${NEXUS_REPO:-}"
        NTFY_URL="${NTFY_URL:-}"
        LLVM="${LLVM:-false}"
        LD="${LD:-}"
        GH_TOKEN="${GH_TOKEN:-}"
    fi
}

##
# Detects the latest stable kernel version by fetching release data from kernel.org.
# It intelligently filters for 'mainline' or 'stable' releases that are not
# release candidates (i.e., do not contain '-rc').
##
detect_latest_kernel() {
    # Get releases JSON quietly, with a 30-second timeout
    local releases_json
    releases_json=$(curl --max-time 30 ${CURL_OPTS:- -sL} https://www.kernel.org/releases.json) || {
        echo "Failed to fetch releases from kernel.org" >&2
        return 1
    }

    # Extract version with proper error handling
    local version
    #version=$(echo "$releases_json" | \
    #         jq -r '.releases[] | select(.moniker == "stable" and (.iseol == false or .iseol == null)) | .version' | \
    #         sort -V | tail -n1 | sed 's/^v//' 2>/dev/null)

    version=$(echo "$releases_json" | \
        jq -r '.releases[] | select((.moniker == "mainline" or .moniker == "stable") and (.iseol == false or .iseol == null) and (.version | test("-rc") | not)) | .version' | \
        sort -V | tail -n1 | sed 's/^v//' 2>/dev/null)

    # Validate version format
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
        echo "Invalid version format detected" >&2
        return 1
    fi

    echo "$version"
}

##
# Parses command-line arguments and sets the corresponding global flags and variables.
# Handles options like --llvm, --rt, --arch, etc.
##
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --llvm) USE_LLVM=true ;;
            --rt) USE_RT=true ;;
            --vm) USE_VM=true ;;
            --add-patches) ADD_PATCHES=true ;;
            --upload-nexus) UPLOAD_NEXUS=true ;;
            --upload-pkgcloud|--upload-packagecloud) UPLOAD_PACKAGECLOUD=true ;;
            --publish) PUBLISH_ONLY=true ;;
            --dry-run) DRY_RUN=true ;;
	    --menuconfig) MENUCONFIG=true ;;
            --arch)
                shift
                [[ $# -eq 0 ]] && fatal "--arch requires an argument"
                ARCH="$1"
                ;;
            --cross-compile)
                shift
                [[ $# -eq 0 ]] && fatal "--cross-compile requires an argument"
                CROSS_COMPILE="$1"
                ;;
            -h|--help) usage ;;
            [0-9]*.[0-9]*) KERNEL_VERSION="$1" ;;
            --clean|--cleanup) CLEAN_BUILD=true ;;
            --suffix)
                shift
                [[ $# -eq 0 ]] && fatal "--suffix requires an argument"
                SUFFIX="$1"
                ;;
            *) fatal "Unknown option: $1" ;;
        esac
        shift
    done
}

##
# Displays the script's usage instructions and exits.
##
usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [version] [options]
Options:
  --clean                        Cleans the build directory
  --llvm                         Use LLVM/clang toolchain
  --rt                           Apply RT patches
  --vm                           Build a stripped-down VM kernel
  --add-patches                  Apply patches from configured patchdir
  --upload-nexus                 Upload built packages to Nexus
  --upload-pkgcloud              Upload packages to Packagecloud
  --publish                      Only publish release to GitHub (no build)
  --dry-run                      Build and package without uploading or publishing
  --menuconfig                   Runs make menuconfig on a config
  --arch <arch>                  Set target architecture (e.g. x86_64, arm64)
  --cross-compile <prefix>       Set cross-compiler prefix (e.g. aarch64-linux-gnu-)
  --suffix <str>                 Set custom localversion suffix
  -h, --help                     Show this help

Examples:
  $SCRIPT_NAME                    # Builds latest vanilla kernel
  $SCRIPT_NAME 6.9.3 --vm         # Builds stripped kernel for 6.9.3
  $SCRIPT_NAME 6.9.3 --arch arm64 --cross-compile aarch64-linux-gnu- --suffix test
  $SCRIPT_NAME 6.9.3 --publish    # Only publish GitHub release
  $SCRIPT_NAME 6.9.3 --dry-run    # Build and package without uploading or publishing
EOF
    exit 0
}

##
# Generates a diff of the kernel configuration.
# It compares the final '.config' file used for the build against a baseline
# configuration file (e.g., 'vanilla-x86_64.config') to show what has changed.
# The result is saved to a file in the release directory.
##
config_diff() {
    # Determine the configuration variant based on flags
    local config_variant="vanilla"
    if [[ "$USE_VM" == true ]]; then
        config_variant="vm"
    elif [[ "$USE_RT" == true ]]; then
        config_variant="rt"
    fi

    # Define the baseline config file path, preferring arch-specific
    local arch_config_source="${CONFIGDIR}/${config_variant}-${ARCH}.config"
    local generic_config_source="${CONFIGDIR}/${config_variant}.config"
    local config_source=""

    if [[ -f "$arch_config_source" ]]; then # Always prefer arch-specific
        config_source="$arch_config_source"
    elif [[ -z "$CROSS_COMPILE" && -f "$generic_config_source" ]]; then # Fallback only for native builds
        config_source="$generic_config_source"
    else
        if [[ -n "$CROSS_COMPILE" ]]; then
            log "Cross-compiling, but no baseline arch-specific config found at ${arch_config_source}. Skipping diff." "WARN"
        else
            log "No baseline config found for variant '${config_variant}' (arch '${ARCH}'). Skipping diff." "WARN"
        fi
        return
    fi

    local active_config="${SOURCEDIR}/.config"

    # Validate that the active config file exists
    [[ ! -f "$active_config" ]] && fatal "Missing active kernel config: $active_config"

    # Ensure that the diffconfig tool exists and is executable
    if [[ ! -x "${SOURCEDIR}/scripts/diffconfig" ]]; then
        fatal "diffconfig tool not found or not executable at ${SOURCEDIR}/scripts/diffconfig"
    fi

    # Ensure the release directory exists
    mkdir -p "$RELEASEDIR"

    log "Generating kernel config differences for '$config_variant'..."
    "${SOURCEDIR}/scripts/diffconfig" "$config_source" "$active_config" > "$RELEASEDIR/config_changes-${config_variant}.diff"
    log "Config changes stored at $RELEASEDIR/config_changes-${config_variant}.diff"

    # Safely enhance the diff output with markdown formatting for GitHub release notes
    log "Attempting to enrich config diff for markdown..."
    local enriched_file="${RELEASEDIR}/config_changes-${config_variant}-enriched.md"
    local error_log
    # Run the enricher, write its stdout to the enriched file, and capture stderr
    if ! error_log=$(enrich_diff_markdown "$RELEASEDIR/config_changes-${config_variant}.diff" > "$enriched_file" 2>&1); then
        log "Enriching config diff failed for variant '$config_variant'. This will not stop the build." "WARN"
        log "Error details from enricher: ${error_log}" "DEBUG"
        # Create a fallback markdown file with the raw diff and a warning.
        {
            echo "### Configuration Changes Analysis"
            echo ""
            echo "> **Warning:** Automatic analysis of config changes failed. The raw diff is provided below."
            echo '```diff'
            cat "$RELEASEDIR/config_changes-${config_variant}.diff"
            echo '```'
        } > "$enriched_file"
        log "Created a fallback enriched file with the raw diff at ${enriched_file}"
    else
        log "Enriched config changes stored at ${enriched_file}"
    fi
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
# Publishes the build artifacts to GitHub as a new release.
# It commits any local changes, creates a Git tag for the version,
# crafts a release description from the enriched config diffs, and uploads
# the final .zip archives as release assets.
##
release_to_github() {
    if [[ "$DRY_RUN" == true ]]; then
        log "Dry run: skipping GitHub release and asset publication for $1." "INFO"
        return
    fi

    pushd "/gitrepo" >/dev/null || fatal "Cannot change directory to Git repo"
    
    # Step 1: Set the Git repository's directory as safe.
    git config --global --add safe.directory /gitrepo

    # Step 2: Set up GitHub authentication.
    command -v gh >/dev/null || fatal "GitHub CLI (gh) is required for release publishing"
    if [[ -z "$GH_TOKEN" ]]; then
        fatal "GitHub token (GH_TOKEN) is missing. Authentication will fail."
    fi
    export GH_TOKEN="${GH_TOKEN}"
    gh auth status || fatal "GitHub authentication failed"
    gh auth setup-git || fatal "GitHub authentication setup for git failed"

    # Step 3: Set up the MAINTAINER information.
    if [[ ! "$MAINTAINER" =~ .*\<.*@.*\> ]]; then
        fatal "Invalid MAINTAINER format: '$MAINTAINER'. Expected format: 'Name <email@example.com>'"
    fi
    MAINTAINER_NAME="${MAINTAINER%% <*}"  # Extract name
    MAINTAINER_EMAIL="${MAINTAINER##*<}"    # Extract email
    MAINTAINER_EMAIL="${MAINTAINER_EMAIL%>}"
    git config --global user.name "$MAINTAINER_NAME"
    git config --global user.email "$MAINTAINER_EMAIL"
    log "MAINTAINER is set to: ${MAINTAINER_NAME} <${MAINTAINER_EMAIL}>"

    # Step 4: Commit configuration files (or any local changes) to the repo.
    # Note: Adjust the files to commit as necessary.
    git add .
    git commit -m "$1" || log "No changes to commit"


    # Step 5: Create a tag if it doesn’t exist, warn if it does.
    local version="$1"
    if git rev-parse "$version" >/dev/null 2>&1; then
        log "[WARN] Tag '$version' already exists. Continuing as requested."
    else
        git tag "$version"
        git push --tags
    fi

    # Step 6: Push commits.
    git push

    # Step 7: Craft a release readme from the enriched changelogs.
    local release_notes="${HOME}/release.md"
    {
        echo "Kernel release: $version"
        echo ""
        echo "Includes:"
        echo "- linux-image"
        echo "- linux-headers"
        echo "- linux-libc-dev"
        echo ""
        echo "Variants:"
        if [[ -f "${RELEASEDIR}/config_changes-vanilla-enriched.md" ]]; then
            echo "- vanilla-kernel: full Debian-based config"
        fi

        if [[ -f "${RELEASEDIR}/config_changes-vm-enriched.md" ]]; then
            echo "- vm-kernel: minimal driver footprint for virtual machines"
        fi

        if [[ -f "${RELEASEDIR}/config_changes-rt-enriched.md" ]]; then
            echo "- rt-kernel: real-time configuration"
        fi
        echo ""
        echo "Source code is included as a ZIP archive (quilt format)"
        echo "Built with a mildly cursed Bash script."
        echo ""
        echo "PS: We’ve taken the liberty of summarizing the configuration diff—because transparency is our middle name."
    } > "$release_notes"

    # Loop over all expected config variants (even if a diff file is missing for some, that’s fine)
    for variant in vanilla vm rt; do
        local diff_file="${RELEASEDIR}/config_changes-${variant}-enriched.md"
        if [[ -f "$diff_file" && -s "$diff_file" ]]; then
            echo "" >> "$release_notes"
            echo "## ${variant} configuration changes" >> "$release_notes"
            echo "" >> "$release_notes"
            cat "$diff_file" >> "$release_notes"
        else
            log "No enriched config diff found for variant '$variant'; skipping."
        fi
    done

    # Step 8: Loop through all the release assets.
    mapfile -t assets < <(find "$RELEASEDIR" -type f \( -name "*${version}*.zip" -o -name "*${version}*.zip.sha256sum" \))
    if [[ ${#assets[@]} -eq 0 ]]; then
        fatal "No release assets found in $RELEASEDIR"
    fi
    log "Attaching the following assets to release: ${assets[*]}"

    # Check if release exists
    if gh release view "$version" >/dev/null 2>&1; then
        log "Release for tag $version exists. Checking for asset conflicts."
        for asset in "${assets[@]}"; do
            asset_name="$(basename "$asset")"
            if gh release view "$version" --json assets | grep -qF "\"name\": \"${asset_name}\""; then
                echo "[WARN] Asset $asset_name already exists on release $version."
                read -p "Do you want to delete and replace $asset_name? [y/N]: " ans
                if [[ "$ans" =~ ^[Yy]$ ]]; then
                    gh release delete-asset "$version" "$asset_name" --yes || log "[WARN] Failed to delete asset $asset_name"
                    gh release upload "$version" "$asset" --clobber
                else
                    log "Skipping upload of $asset_name as requested."
                fi
            else
                gh release upload "$version" "$asset"
            fi
        done
    else
        # Step 9: Create a draft GitHub release with the release notes and assets.
        gh release create "$version" -t "Kernel release: $version" -F "$release_notes" "${assets[@]}"
        log "Release $version published to GitHub as a draft."
    fi
    popd >/dev/null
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
                if ! echo "$file_type" | grep -qi "XZ\|xz"; then
                    log "File type detection says: $file_type (expected XZ). Proceeding with tar test." "DEBUG"
                fi
                ;;
            zst)
                if ! echo "$file_type" | grep -qi "Zstandard\|zst"; then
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
# Configures the kernel source tree by running 'make olddefconfig'.
# This command takes an existing .config file and updates it to be valid for the
# current kernel version, resolving any new or removed options non-interactively.
##
configure_kernel() {
    [[ -z "$SOURCEDIR" ]] && fatal "SOURCEDIR is not set"

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to enter source directory: $SOURCEDIR"

    # Build up the make options
    local make_opts=()

    if [[ "$USE_LLVM" == true || "${LLVM:-false}" == true ]]; then
        make_opts+=("LLVM=1" "LLVM_IAS=1")
    fi

    if [[ -n "${CCOPTS:-}" ]]; then
        if [[ -n "$CROSS_COMPILE" ]]; then
            local cross_cc="${CCOPTS/gcc/${CROSS_COMPILE}gcc}"
            make_opts+=("CC=${cross_cc}" "HOSTCC=${CCOPTS}")
        else
            make_opts+=("CC=${CCOPTS}" "HOSTCC=${CCOPTS}")
        fi
    fi

    if [[ -n "${LD:-}" ]]; then
        if command -v "${LD}" >/dev/null 2>&1; then
            make_opts+=( "LD=${LD}" )
        else
            log "Requested linker '${LD}' not found in PATH; skipping LD override" "WARN"
        fi
    fi

    make_opts+=("-j$(nproc)" "olddefconfig")
    log "Running make olddefconfig with options: ${make_opts[*]}"
    make ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "${make_opts[@]}"

    popd >/dev/null
}

##
# Prepares the kernel source tree for a build.
# This is a high-level function that orchestrates fetching the sources,
# copying the correct baseline .config file, applying any automated tweaks
# (like for LLVM or RT), and running the initial configuration step.
##
prepare_source_tree() {
    # Ensure we have a valid config loaded
    parse_config

    # Fetch the sources if not already fetched
    fetch_sources

    # Select and copy a baseline configuration
    local config_variant="vanilla"
    [[ "$USE_VM" == true ]] && config_variant="vm"
    [[ "$USE_RT" == true ]] && config_variant="rt"

    # Prefer architecture-specific config, fall back to generic
    local arch_config_source="${CONFIGDIR}/${config_variant}-${ARCH}.config"
    local generic_config_source="${CONFIGDIR}/${config_variant}.config"
    local config_source=""

    if [[ -f "$arch_config_source" ]]; then # Always prefer arch-specific
        config_source="$arch_config_source"
    elif [[ -z "$CROSS_COMPILE" && -f "$generic_config_source" ]]; then # Fallback only for native builds
        config_source="$generic_config_source"
    else
        if [[ -n "$CROSS_COMPILE" ]]; then
            fatal "Cross-compiling, but architecture-specific config not found: ${arch_config_source}"
        else
            fatal "Missing kernel config: Tried ${arch_config_source} and ${generic_config_source}"
        fi
    fi

    log "Copying baseline configuration from $config_source"
    cp "$config_source" "${SOURCEDIR}/.config"

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to enter source directory: $SOURCEDIR"

    # Apply optional adjustments based on build mode
    apply_llvm_tweaks
    apply_rt_tweaks
    disable_signing

    # Preconfigure the kernel; this applies any non-interactive changes
    # that you want even before interactive tweaking.
    configure_kernel

    popd >/dev/null
}

##
# Provides an interactive way to modify the kernel configuration.
# It prepares the source tree just like a normal build, then launches
# 'make menuconfig' to allow the user to make changes. Afterward, it archives
# the new configuration.
##
run_menuconfig() {
    [[ ! -t 0 ]] && fatal "Menuconfig requires interactive terminal"

    # Prepare the source tree in a consistent way with the rest of the build system.
    prepare_source_tree

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to enter source directory: $SOURCEDIR"

    # Launch interactive menuconfig
    log "Entering interactive menuconfig; adjust your kernel configuration and save changes when done."
    make menuconfig
    popd >/dev/null

    # Archive the final configuration for future reproducibility.
    archive_config

    log "Menuconfig complete. To build:"
    log "  $0 ${KERNEL_VERSION} \\"
    [[ "$USE_VM" == true ]] && log "    --vm \\"
    [[ "$USE_RT" == true ]] && log "    --rt \\"
    [[ "$USE_LLVM" == true ]] && log "    --llvm"
    exit 0
}

##
# Modifies the kernel .config file to disable module and kernel image signing.
# This is useful to prevent build failures in environments where signing keys
# are not configured.
##
disable_signing() {
    [[ -z "$SOURCEDIR" ]] && fatal "SOURCEDIR not set; cannot disable signing"

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to enter source directory: $SOURCEDIR"
    log "Disabling kernel signing to avoid build failures due to missing keys"

    # Disable trusted keys & revocation keys. These disable any signing checks.
    if ! ./scripts/config --disable SYSTEM_TRUSTED_KEYS; then
        fatal "Failed to disable SYSTEM_TRUSTED_KEYS"
    fi
    if ! ./scripts/config --disable SYSTEM_REVOCATION_KEYS; then
        fatal "Failed to disable SYSTEM_REVOCATION_KEYS"
    fi
    if ! ./scripts/config --set-str CONFIG_SYSTEM_TRUSTED_KEYS ""; then
        fatal "Failed to unset CONFIG_SYSTEM_TRUSTED_KEYS"
    fi

    popd >/dev/null
}

##
# Applies custom patches to the kernel source tree.
# It looks for any '.patch' files in the configured PATCHDIR and applies them using 'patch -p1'.
##
apply_patches() {
    if [[ "$ADD_PATCHES" != true ]]; then
        log "Patch application is disabled. Skipping."
        return
    fi

    [[ -z "$PATCHDIR" ]] && fatal "PATCHDIR is not set"
    [[ -d "$PATCHDIR" ]] || fatal "Patch directory does not exist: $PATCHDIR"

    shopt -s nullglob
    local patches=("$PATCHDIR"/*.patch)

    if [[ ${#patches[@]} -eq 0 ]]; then
        log "No patches to apply in $PATCHDIR"
        return
    fi

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to change to source directory: $SOURCEDIR"

    for patch in "${patches[@]}"; do
        log "Preparing to apply patch: $patch"

        # Optional dry-run check to see if patch is applicable
        if patch --dry-run -N -p1 < "$patch" > /dev/null 2>&1; then
            log "Dry-run successful, applying patch: $patch"
            patch -N -p1 < "$patch" || fatal "Failed to apply patch: $patch"
        else
            log "Patch $patch appears to have been already applied or is not applicable. Skipping."
        fi
    done

    popd >/dev/null
}

##
# The main kernel compilation function.
# It runs 'make' to build the kernel, then 'make modules', and finally
# 'make bindeb-pkg' to create the Debian packages (.deb).
##
build_kernel() {
    [[ -z "$SOURCEDIR" ]] && fatal "SOURCEDIR not set for build"
    [[ ! -d "$SOURCEDIR" ]] && fatal "Source directory does not exist: $SOURCEDIR"

    pushd "$SOURCEDIR" >/dev/null || fatal "Failed to enter source directory: $SOURCEDIR"

    # Build up the make parameters as an array.
    local make_params=()

    # Preserve compiler options; avoid eval by using arrays directly
    if [[ -n "${CCOPTS:-}" ]]; then
        if [[ -n "$CROSS_COMPILE" ]]; then
            # For cross-compiling, construct the CROSS_COMPILE-prefixed compiler
            # Note: This assumes CCOPTS is a simple command like 'gcc' or 'clang'
            local cross_cc="${CCOPTS/gcc/${CROSS_COMPILE}gcc}"
            make_params+=("CC=${cross_cc}" "HOSTCC=${CCOPTS}")
        else
            make_params+=("CC=${CCOPTS}" "HOSTCC=${CCOPTS}")
        fi
    fi

    # Set LLVM options if enabled.
    if [[ "$USE_LLVM" == true || "${LLVM:-false}" == true ]]; then
        make_params+=( "LLVM=1" "LLVM_IAS=1" )
    fi

    local jobs
    jobs=$(nproc)

    log "Building kernel with ${jobs} parallel jobs"
    log "Running: make -j${jobs} ${make_params[*]}"

    # Build the kernel
    make -j"${jobs}" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "${make_params[@]}" || fatal "Kernel build failed"

    # Build kernel modules
    log "Building kernel modules..."
    make -j"${jobs}" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "${make_params[@]}" modules || fatal "Kernel modules build failed"

    # Package kernel into a deb package; fallback LOCALVERSION to 'custom' if not provided.
    log "Packaging kernel with deb-pkg..."
    make -j"${jobs}" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "${make_params[@]}" bindeb-pkg LOCALVERSION=-${SUFFIX:-toeirei} || fatal "Kernel packaging failed"

    popd >/dev/null
}

##
# Creates a Debian "meta-package" using 'equivs-build'.
# This is a small, empty package whose sole purpose is to depend on the actual
# kernel packages (image, headers, libc-dev). This provides a convenient way
# to install a complete kernel set with a single package name (e.g., 'vanilla-kernel').
##
metapackage() {
    # Ensure required variables are set
    [[ -z "${BUILDPATH:-}" ]] && fatal "BUILDPATH is not set"
    [[ -z "${KERNEL_VERSION:-}" ]] && fatal "KERNEL_VERSION is not set"

    # If the kernel version is in x.y format, append .0
    if [[ "$KERNEL_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
        normalized_version="${KERNEL_VERSION}.0"
    else
        normalized_version="${KERNEL_VERSION}"
    fi

    # Determine build variant based on flags and compute the localversion suffix.
    local package_name=""
    local localversion=""

    # Determine debian architecture from kernel make ARCH
    local deb_arch
    if [[ "$ARCH" == "x86_64" ]]; then
        deb_arch="amd64"
    elif [[ "$ARCH" == "arm64" ]]; then
        deb_arch="arm64"
    else
        fatal "Cannot determine debian architecture for ARCH=${ARCH}"
    fi

    if [[ "$USE_RT" == true ]]; then
        package_name="rt-kernel"
        localversion="-rt"
    elif [[ "$USE_VM" == true ]]; then
        package_name="vm-kernel"
        localversion="-vm"
    else
        package_name="vanilla-kernel"
        localversion=""
    fi

    # Append the base local version (e.g. "toeirei" by default, or whatever is set in SUFFIX)
    localversion+="-${SUFFIX:-toeirei}"

    log "Packaging kernel meta-package: ${package_name}"
    log "Computed localversion string: ${localversion}"
    log "Using kernel version: ${normalized_version}"

    # Set up the dependency list based on the normalized kernel version and variant
    local depends="linux-image-${normalized_version}${localversion},linux-headers-${normalized_version}${localversion},linux-libc-dev"

    # Create a package directory for the current build
    local pkg_dir="${BUILDPATH}/${package_name}"
    mkdir -p "$pkg_dir" || fatal "Failed to create package directory: $pkg_dir"

    local cfg_file="${pkg_dir}/${package_name}.cfg"
    log "Generating Debian meta-package config at: ${cfg_file}"


    # Create postinst script to trigger reboot notification
    cat >"${pkg_dir}/postinst" <<POSTINST
#!/bin/sh
touch /run/reboot-required
echo "A new kernel was installed. Please reboot your system." > /run/reboot-required
POSTINST
    chmod 0755 "${pkg_dir}/postinst"

    # Generate the configuration file for the Debian meta-package
    cat <<EOF >"$cfg_file"
Section: kernel
Priority: optional
Homepage: ${HOMEPAGE:-http://example.com}
Standards-Version: ${normalized_version}

Package: ${package_name}
Version: ${normalized_version}${localversion}
Maintainer: ${MAINTAINER:-Your Name <email@example.com>}

Depends: ${depends}
Provides: kernel-image
Replaces: kernel-image
Conflicts: kernel-image
Architecture: ${deb_arch}
Description: Meta-Package for the ${package_name} built on kernel version ${normalized_version}
Post-Inst: postinst
EOF

    log "Assembling Debian meta-package for arch ${deb_arch} using equivs-build"
    pushd "$pkg_dir" >/dev/null || fatal "Unable to change to package directory: $pkg_dir"
    if ! equivs-build --arch "${deb_arch}" "${cfg_file}"; then
        popd >/dev/null
        fatal "Failed to build Debian meta-package using equivs-build"
    fi
    popd >/dev/null

    log "Debian meta-package generated successfully: ${package_name} (version: ${normalized_version}${localversion})"
}


##
# Packages the final build artifacts into a distributable format.
# It finds all the generated .deb files (excluding debug symbols), and bundles
# them into a single .zip archive, which is then placed in the release directory.
# A SHA256 checksum for the zip file is also generated.
##
package_kernel() {
    # Determine debian architecture from kernel make ARCH
    local deb_arch
    if [[ "$ARCH" == "x86_64" ]]; then
        deb_arch="amd64"
    elif [[ "$ARCH" == "arm64" ]]; then
        deb_arch="arm64"
    else
        fatal "Cannot determine debian architecture for ARCH=${ARCH}"
    fi

    # Recursively find all .deb files in BUILDPATH for the current architecture.
    mapfile -t all_debs < <(find "$BUILDPATH" -type f \( -name "*_${deb_arch}.deb" -o -name "*_all.deb" \))

    # Ensure we found at least one .deb file.
    if [[ ${#all_debs[@]} -eq 0 ]]; then
        fatal "No .deb packages found in $BUILDPATH for architecture ${deb_arch}"
    fi

    # Filter out debug packages which typically contain "dbg" or "dbgsym" in their names.
    local debs=()
    for deb in "${all_debs[@]}"; do
        if [[ "$deb" == *dbg*.deb || "$deb" == *dbgsym*.deb ]]; then
            log "Skipping debug symbols package: $deb"
        else
            debs+=("$deb")
        fi
    done

    # Abort if, after filtering, no packages remain.
    if [[ ${#debs[@]} -eq 0 ]]; then
        fatal "No non-debug .deb packages found in $BUILDPATH for architecture ${deb_arch}"
    fi

    mkdir -p "$RELEASEDIR" || fatal "Failed to create release directory: $RELEASEDIR"

    # Determine build flavor.
    local flavor="vanilla"  # default flavor
    if [[ "$USE_RT" == true ]]; then
        flavor="rt"
    elif [[ "$USE_VM" == true ]]; then
        flavor="vm"
    fi

    # Append _llvm if LLVM is enabled.
    local llvm_tag=""
    if [[ "$USE_LLVM" == true || "${LLVM:-false}" == true ]]; then
        llvm_tag="_llvm"
    fi

    # Optional custom tag if defined.
    local custom_tag=""
	if [[ -n "${SUFFIX:-}" ]]; then
		custom_tag="_${SUFFIX}"
	else
		custom_tag="_toeirei"
	fi

    # Construct the zip name using your schema: <flavor>_<version>_<arch>[_llvm][_<custom>].zip
    local zipname="${flavor}-kernel_${KERNEL_VERSION}_${deb_arch}${llvm_tag}${custom_tag}.zip"
    log "Packaging .deb files into $zipname"

    # Create a zip archive containing only the filtered .deb packages.
    zip -j "$RELEASEDIR/$zipname" "${debs[@]}" || fatal "Zip packaging failed"

    # Generate a SHA-256 checksum for the zip file.
    local checksum_file="$RELEASEDIR/${zipname}.sha256sum"
    sha256sum "$RELEASEDIR/$zipname" > "$checksum_file" || fatal "Checksum generation failed"
    log "Checksum generated at $checksum_file"
}

##
# Uploads the generated Debian packages to remote repositories.
# It supports uploading to both Packagecloud and/or a Nexus repository,
# based on the command-line flags and configuration.
##
upload_kernel() {
    if [[ "$DRY_RUN" == true ]]; then
        if [[ "$UPLOAD_PACKAGECLOUD" == true || "$UPLOAD_NEXUS" == true ]]; then
            log "Dry run: skipping Packagecloud and Nexus package uploads." "INFO"
        fi
        return
    fi

    # If neither upload flag is enabled, simply return.
    [[ "$UPLOAD_PACKAGECLOUD" == false && "$UPLOAD_NEXUS" == false ]] && return

    # Determine debian architecture from kernel make ARCH
    local deb_arch
    if [[ "$ARCH" == "x86_64" ]]; then
        deb_arch="amd64"
    elif [[ "$ARCH" == "arm64" ]]; then
        deb_arch="arm64"
    else
        fatal "Cannot determine debian architecture for ARCH=${ARCH}"
    fi

    # Gather all .deb files for the current architecture from BUILDPATH.
    mapfile -t debs < <(find "$BUILDPATH" -maxdepth 2 -type f \( -name "*_${deb_arch}.deb" -o -name "*_all.deb" \))

    if [[ ${#debs[@]} -eq 0 ]]; then
         fatal "No deb packages found in $BUILDPATH for architecture ${deb_arch}"
    fi

    if [[ "$UPLOAD_PACKAGECLOUD" == true ]]; then
        [[ -z "$PACKAGECLOUD_DEB" ]] && fatal "PACKAGECLOUD_DEB not set"
        log "Uploading to Packagecloud" "INFO"
        for pkg in "${debs[@]}"; do
            # Skip debug packages (they tend to be huge)
            if [[ "$pkg" == *dbg*.deb || "$pkg" == *dbgsym*.deb ]]; then
                log "Skipping debug package: $pkg for Packagecloud"
                continue
            fi

            # Attempt to push the package with retries
            local attempt success=0 output
            for attempt in {1..3}; do
                if output=$(package_cloud push "$PACKAGECLOUD_DEB" "$pkg" 2>&1); then
                    log "Successfully uploaded $pkg to Packagecloud on attempt $attempt."
                    success=1
                    break
                else
                    if [[ "$output" == *"Filename has already been taken"* ]]; then
                        log "Package $(basename "$pkg") already exists on Packagecloud. Skipping."
                        success=1
                        break
                    fi
                    log "Attempt $attempt to push $(basename "$pkg") to Packagecloud failed. Retrying in 2 seconds... Error: $output" "WARN"
                    sleep 2
                fi
            done
            if [[ $success -ne 1 ]]; then
                log "Failed to upload $pkg to Packagecloud after 3 attempts. Skipping this package." "ERROR"
            fi

            # Optional: If you have a second Packagecloud repository, push there too.
            if [[ -n "${PACKAGECLOUD_DEB2:-}" ]]; then
                success=0
                for attempt in {1..3}; do
                    if output=$(package_cloud push "$PACKAGECLOUD_DEB2" "$pkg" 2>&1); then
                        log "Successfully uploaded $pkg to secondary Packagecloud repo on attempt $attempt."
                        success=1
                        break
                    else
                        if [[ "$output" == *"Filename has already been taken"* ]]; then
                            log "Package $(basename "$pkg") already exists in secondary Packagecloud repo. Skipping."
                            success=1
                            break
                        fi
                        log "Attempt $attempt to push $(basename "$pkg") to secondary Packagecloud repo failed. Retrying in 2 seconds... Error: $output" "WARN"
                        sleep 2
                    fi
                done
                if [[ $success -ne 1 ]]; then
                    log "Failed to upload $pkg to secondary Packagecloud repo after 3 attempts." "ERROR"
                fi
            fi
        done
    fi

    if [[ "$UPLOAD_NEXUS" == true ]]; then
         [[ -z "$NEXUS_USER" || -z "$NEXUS_PW" || -z "$NEXUS_REPO" ]] && fatal "Nexus credentials or repo not configured"
         log "Uploading to Nexus" "INFO"
         for pkg in "${debs[@]}"; do
			curl --max-time 60 -u "${NEXUS_USER}:${NEXUS_PW}" -H "Content-Type: multipart/form-data" --data-binary "@${pkg}" "${NEXUS_REPO}"
         done
    fi
}

##
# Cleans up temporary files and directories created during the build process.
# This includes the extracted source directory, build metadata, and intermediate package files.
##
cleanup_artifacts() {
    log "Starting cleanup of build artifacts..."

    # Remove the extracted source directory with safety guards.
    if [[ -n "${SOURCEDIR:-}" && -d "$SOURCEDIR" && "$SOURCEDIR" != "/" ]]; then
        log "Removing source directory: $SOURCEDIR"
        rm -rf "$SOURCEDIR" || log "Warning: Failed to remove $SOURCEDIR"
    fi

    # Optionally remove the downloaded tarball.
    #local tarball_path="$BUILDPATH/linux-${KERNEL_VERSION}.tar.xz"
    #if [[ -f "$tarball_path" ]]; then
    #    log "Removing tarball: $tarball_path"
    #    rm -f "$tarball_path" || log "Warning: Failed to remove $tarball_path"
    #fi

    # Remove built .deb packages and build metadata files with safety checks.
    if [[ -n "${BUILDPATH:-}" && -d "$BUILDPATH" && "$BUILDPATH" != "/" ]]; then
        log "Removing generated .deb packages and build metadata from $BUILDPATH"
        find "$BUILDPATH" -maxdepth 1 -type f \( -name '*.deb' -or -name '*.buildinfo' -or -name '*.changes' \) -exec rm -f {} +
    fi

    # Remove extracted kernel directories (e.g. linux-6.14.6) with safety checks.
    if [[ -n "${BUILDPATH:-}" && -d "$BUILDPATH" ]]; then
        while IFS= read -r -d '' dir; do
            if [[ -d "$dir" && "$dir" != "/" ]]; then
                log "Removing extracted kernel directory: $dir"
                rm -rf "$dir" || log "Warning: Failed to remove directory $dir"
            fi
        done < <(find "$BUILDPATH" -maxdepth 1 -type d -name 'linux-*' -print0)
    fi

    # Remove meta-package directories (e.g., vanilla-kernel, rt-kernel, vm-kernel) with safety checks.
    if [[ -n "${BUILDPATH:-}" && -d "$BUILDPATH" ]]; then
        while IFS= read -r -d '' meta_dir; do
            if [[ -d "$meta_dir" && "$meta_dir" != "/" ]]; then
                log "Removing meta-package directory: $meta_dir"
                rm -rf "$meta_dir" || log "Warning: Could not remove meta-package directory $meta_dir"
            fi
        done < <(find "$BUILDPATH" -maxdepth 1 -type d -name '*kernel' -print0)
    fi

    # Remove Debian source package files (.dsc, .orig.tar.gz, .debian.tar.*, etc.) with safety checks.
    # These can cause dpkg-source to crash if left from previous failed builds.
    if [[ -n "${BUILDPATH:-}" && -d "$BUILDPATH" && "$BUILDPATH" != "/" ]]; then
        log "Removing stale Debian source package files from $BUILDPATH"
        find "$BUILDPATH" -maxdepth 1 -type f \( -name '*.dsc' -or -name '*.orig.tar.*' -or -name '*.debian.tar.*' \) -exec rm -f {} + 2>/dev/null || true
    fi

    log "Cleanup completed."
}

##
# Logs a summary of the build environment and configuration.
# This includes kernel version, CPU count, toolchain info, and enabled build options.
##
log_environment() {
    log $"Build Environment:
Kernel: ${KERNEL_VERSION} | CPUs: $(nproc) | Mem: $(free -h | awk '/Mem:/{print $2}')
Toolchain: $(gcc --version | head -n1) | CC: ${CCOPTS:-system default}
Options: LLVM=$USE_LLVM, RT=$USE_RT, VM=$USE_VM, PATCHES=$ADD_PATCHES, DRY_RUN=$DRY_RUN, UPLOAD_NEXUS=$UPLOAD_NEXUS, UPLOAD_PACKAGECLOUD=$UPLOAD_PACKAGECLOUD" "INFO"
}

##
# Archives the final '.config' file used for the build.
# It copies the file from the source directory to the config directory, renaming it
# to match the build flavor and architecture (e.g., 'vm-arm64.config') for future use.
##
archive_config() {
    [[ -z "$SOURCEDIR" || -z "$CONFIGDIR" ]] && fatal "SOURCEDIR or CONFIGDIR not set"

    local flavor="vanilla" # Default flavor
    if [[ "$USE_RT" == true ]]; then
        flavor="rt"
    elif [[ "$USE_VM" == true ]]; then
        flavor="vm"
    fi

    local target_config_path="${CONFIGDIR}/${flavor}-${ARCH}.config"

    log "Archiving .config to ${target_config_path}"
    cp "${SOURCEDIR}/.config" "$target_config_path" || \
        log "Failed to archive .config for flavor '${flavor}' and arch '${ARCH}'. Continuing build." "WARN"
}

##
# Applies kernel configuration tweaks specific to building with LLVM/Clang.
# This typically involves enabling Link-Time Optimization (LTO).
##
apply_llvm_tweaks() {
    [[ "$USE_LLVM" != true ]] && return
    [[ -z "$SOURCEDIR" ]] && fatal "SOURCEDIR is not set"

    pushd "$SOURCEDIR" >/dev/null || fatal "Cannot enter $SOURCEDIR"
    log "Applying LLVM-specific kernel config tweaks (LTO enabled)"
    ./scripts/config --enable LTO_CLANG
    ./scripts/config --enable LTO_CLANG_THIN
    ./scripts/config --disable LTO_NONE
    popd >/dev/null
}

##
# Applies kernel configuration tweaks specific to building a real-time (RT) kernel.
# This enables the PREEMPT_RT option and related scheduler settings.
##
apply_rt_tweaks() {
    [[ "$USE_RT" != true ]] && return
    [[ -z "$SOURCEDIR" ]] && fatal "SOURCEDIR is not set"

    pushd "$SOURCEDIR" >/dev/null || fatal "Cannot enter $SOURCEDIR"
    log "Applying Real-Time kernel scheduler config tweaks"
    ./scripts/config --enable PREEMPT_RT
	./scripts/config --enable PREEMPT_LAZY
    ./scripts/config --set-val PREEMPT 3
    ./scripts/config --set-val SCHED_DEBUG 0
    popd >/dev/null
}

##
# Generates a Debian source package in the '3.0 (quilt)' format.
# This creates the .dsc, .orig.tar.gz, and .debian.tar.xz files needed to
# represent the source code and packaging instructions, then zips them for release.
##
generate_source_package() {
    [[ -z "$SOURCEDIR" || -z "$KERNEL_VERSION" ]] && 
        fatal "Missing vars for source package generation"

    local suffix="${SUFFIX:-toeirei}"
    local package_name="vanilla-kernel"
    [[ "$USE_RT" == true ]] && package_name="rt-kernel"
    [[ "$USE_VM" == true ]] && package_name="vm-kernel"

    pushd "$SOURCEDIR/.." >/dev/null || fatal "Failed to enter source parent dir"

    # Clean up any stale source package files from previous runs to prevent dpkg-source crashes
    # dpkg-source can segfault if it tries to reuse corrupted .orig.tar.gz files
    log "Cleaning up stale source package files..."
    rm -f ${package_name}_${KERNEL_VERSION}*.orig.tar.* \
          ${package_name}_${KERNEL_VERSION}*.dsc \
          ${package_name}_${KERNEL_VERSION}*.debian.tar.* \
          ${package_name}_${KERNEL_VERSION}*.tar.xz 2>/dev/null || true

    # Create orig tarball with the correct directory name for quilt format
    # The directory inside must be named ${package_name}-${KERNEL_VERSION}
    log "Creating upstream tarball..."
    local srcdir_name="$(basename "$SOURCEDIR")"
    local orig_dirname="${package_name}-${KERNEL_VERSION}"
    
    # Use tar's --transform option to rename the directory inside the archive
    tar --transform "s|^${srcdir_name}|${orig_dirname}|" -czf "${package_name}_${KERNEL_VERSION}.orig.tar.gz" "$srcdir_name" || \
        fatal "Failed to create orig tarball"

    pushd "$srcdir_name" >/dev/null || fatal "Failed to enter source dir"

    # Set up minimal debian directory
    mkdir -p debian || fatal "Failed creating debian dir"
    cat > debian/control <<EOF
Source: ${package_name}
Section: kernel
Priority: optional
Maintainer: ${MAINTAINER:-"Kernel Builder <kernel@$(hostname)>"}
Build-Depends: debhelper-compat (= 13), bc, flex, bison, libssl-dev
Standards-Version: 4.6.2

Package: ${package_name}
Architecture: any
Description: Custom built Linux kernel ${KERNEL_VERSION}-${suffix}
 Built using a mildly cursed Bash script
EOF

    # Required packaging files
    echo "13" > debian/compat
    mkdir -p debian/source
    echo "3.0 (quilt)" > debian/source/format
    # do not set local-options; writing "1.0" caused dpkg-source to
    # interpret it as an invalid option ("--1.0") and trigger warnings
    # and, on some environments, a crash. Leave the file absent unless
    # specific options are required.

    # Minimal changelog
    cat > debian/changelog <<EOF
${package_name} (${KERNEL_VERSION}-${suffix}) unstable; urgency=low

  * YOLO-built kernel package
  * Mildly cursed edition

 -- ${MAINTAINER:-"Kernel Builder <kernel@$(hostname)>"}  $(date -R)
EOF

    # Build the package
    # Use --include-removal to properly handle file deletions between kernel versions
    # This prevents dpkg-source's quilt format handler from crashing on missing files
    log "Building source package..."
    dpkg-source -b . || fatal "dpkg-source failed"

    # Move artifacts
    mkdir -p "$RELEASEDIR"

    # Archive the source artifacts
    local archive_name="${package_name}_${KERNEL_VERSION}_${suffix}_source.zip"
    zip -j "$RELEASEDIR/$archive_name" ../${package_name}_${KERNEL_VERSION}* || fatal "Zip packaging failed"

    # SHA256 checksum
    local checksum_file="$RELEASEDIR/${archive_name}.sha256sum"
    sha256sum "$RELEASEDIR/$archive_name" > "$checksum_file" || fatal "Checksum generation failed"

    # Clean up raw source files
    rm -f ../${package_name}_${KERNEL_VERSION}*.dsc ../${package_name}_${KERNEL_VERSION}*.tar.*

    popd >/dev/null # source dir
    popd >/dev/null # source parent dir

    log "Source package archive created: $archive_name"
    log "Checksum generated at $checksum_file"
}

##
# The main entry point of the script.
# It parses configuration and arguments, then routes execution to the appropriate function
# based on the user's request (e.g., run a build, clean up, or show menuconfig).
##
main() {
    # Capture the start time
    local start_time
    start_time=$(date +%s)

    check_required_tools
    check_optional_tools
    parse_config
    parse_args "$@"

    if [[ "$DRY_RUN" == true ]]; then
        log "Dry run enabled: builds and package artifacts will be created, but uploads and publications are disabled." "INFO"
        NTFY_URL=""
    fi

    # Handle version detection
    if [[ -z "$KERNEL_VERSION" ]]; then
        log "No version specified, detecting latest stable version..."
        if ! KERNEL_VERSION=$(detect_latest_kernel 2>/dev/null); then
            fatal "Could not determine latest kernel version"
        fi
        log "Detected latest stable version: $KERNEL_VERSION"
    fi

    # Command routing
    if [[ "${MENUCONFIG:-false}" == true ]]; then
        run_menuconfig
    elif [[ "$PUBLISH_ONLY" == true ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            log "Dry run: skipping --publish GitHub release action." "INFO"
        else
            release_to_github "$KERNEL_VERSION"
        fi
    elif [[ "$CLEAN_BUILD" == true ]]; then
        cleanup_artifacts
    else
        run_standard_build
    fi

    # Calculate and log build duration in HH:MM:SS format
    local end_time elapsed hours minutes seconds elapsed_formatted
    end_time=$(date +%s)
    elapsed=$(( end_time - start_time ))
    hours=$(( elapsed / 3600 ))
    minutes=$(( (elapsed % 3600) / 60 ))
    seconds=$(( elapsed % 60 ))
    elapsed_formatted=$(printf '%02d:%02d:%02d' "$hours" "$minutes" "$seconds")
    log "Build completed successfully in ${elapsed_formatted} (HH:MM:SS)." "INFO"

    exit 0
}

##
# Defines the standard, end-to-end build workflow.
# This function calls all the necessary steps in sequence to go from source code to final packages.
##
run_standard_build() {
    log "Starting build for Linux $KERNEL_VERSION"
    log_environment
    prepare_source_tree
    apply_patches
    generate_source_package
    build_kernel
    metapackage
    upload_kernel
    package_kernel
    config_diff
    archive_config
    cleanup_artifacts

}

# Execute the main function, passing all script arguments to it.
main "$@"
