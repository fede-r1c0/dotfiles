#!/bin/bash
# terragrunt-cache-clean.sh - Clean local Terragrunt/Terraform caches
#
# Removes the local caches that make `terragrunt init` reuse stale state:
#   .terragrunt-cache/     Terragrunt module/unit working copies
#   .terraform/            Terraform init state + provider plugins
#   .terraform.lock.hcl    Provider lockfile (regenerated on next init)
#   $TF_PLUGIN_CACHE_DIR   Shared provider plugin cache (opt-in, --plugin-cache)
#
# Usage: tgclean [PATH] [OPTIONS]
#   -n, --dry-run        Show what would be removed, delete nothing
#   -p, --plugin-cache   Also wipe the shared TF_PLUGIN_CACHE_DIR
#   -L, --list           List cached providers by size, remove nothing
#   -P, --provider NAME  Remove one provider from the shared cache
#   -l, --keep-lockfile  Keep .terraform.lock.hcl files
#   -y, --yes            Skip the confirmation prompt
#   -q, --quiet          Suppress non-essential output
#   -h, --help           Show this help
#   -v, --version        Show version number
#
# Examples:
#   tgclean                          # clean current directory (recursive)
#   tgclean infra/prod               # clean a specific directory
#   tgclean main.tf                  # clean the directory containing that file
#   tgclean -n                       # preview only
#   tgclean --list                   # inspect the shared provider cache
#   tgclean --provider hashicorp/aws # drop one provider, keep the rest
#   tgclean --plugin-cache -y        # full wipe including the shared plugin cache
#
# When to use:
#   - "Incompatible provider version" errors on darwin_arm64
#   - A provider is no longer used but keeps being installed
#   - After changing versions.tf / required_providers
#   - init failing with inconsistent state

set -euo pipefail

# ==============================================================================
# Configuration
# ==============================================================================

readonly VERSION="1.0.0"
SCRIPT_NAME="$(basename "$0")"; readonly SCRIPT_NAME
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; readonly SCRIPT_DIR

# ==============================================================================
# Load Libraries
# ==============================================================================

# shellcheck source=lib/colors.sh
source "${SCRIPT_DIR}/lib/colors.sh"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/logging.sh
source "${SCRIPT_DIR}/lib/logging.sh"
# shellcheck source=lib/validation.sh
source "${SCRIPT_DIR}/lib/validation.sh"

# ==============================================================================
# Configuration Variables
# ==============================================================================

DRY_RUN=false
QUIET=false
ASSUME_YES=false
CLEAN_PLUGIN_CACHE=false
KEEP_LOCKFILE=false
LIST_PROVIDERS=false
PROVIDER_PATTERN=""
TARGET=""

# Cache artifact names, in removal order (directories first)
readonly CACHE_DIRS=(".terragrunt-cache" ".terraform")
readonly LOCKFILE_NAME=".terraform.lock.hcl"

# Counters
DIRS_FOUND=0
FILES_FOUND=0
KB_FOUND=0
KB_REMOVED=0
REMOVE_FAILED=0

# Collected paths
declare -a TARGET_DIRS=()
declare -a TARGET_FILES=()

# Per-path sizes recorded during the scan, so the summary can report what was
# actually freed rather than what was estimated. Keyed by path via two parallel
# arrays because bash 3.2 (the macOS default) has no associative arrays.
declare -a SIZED_PATHS=()
declare -a SIZED_KB=()

# Record a path's measured size, replacing any previous value for that path
# Usage: record_size "/path" 1024
record_size() {
    local path="$1"
    local kb="$2"
    local i=0

    while [[ $i -lt ${#SIZED_PATHS[@]} ]]; do
        if [[ "${SIZED_PATHS[$i]}" == "$path" ]]; then
            SIZED_KB[$i]="$kb"
            return 0
        fi
        i=$((i + 1))
    done

    SIZED_PATHS+=("$path")
    SIZED_KB+=("$kb")
}

# Look up a recorded size, 0 when unknown
# Usage: path_kb "/path"
path_kb() {
    local needle="$1"
    local i=0

    while [[ $i -lt ${#SIZED_PATHS[@]} ]]; do
        if [[ "${SIZED_PATHS[$i]}" == "$needle" ]]; then
            echo "${SIZED_KB[$i]}"
            return 0
        fi
        i=$((i + 1))
    done

    echo 0
}

# ==============================================================================
# Functions
# ==============================================================================

show_help() {
    cat << EOF
${BOLD}terragrunt-cache-clean${NC} v${VERSION} - Clean local Terragrunt/Terraform caches

${BOLD}USAGE${NC}
    $SCRIPT_NAME [PATH] [OPTIONS]

${BOLD}OPTIONS${NC}
    -n, --dry-run        Show what would be removed, delete nothing
    -p, --plugin-cache   Also wipe the shared TF_PLUGIN_CACHE_DIR
    -L, --list           List cached providers by size, remove nothing
    -P, --provider NAME  Remove one provider from the shared cache
    -l, --keep-lockfile  Keep ${LOCKFILE_NAME} files
    -y, --yes            Skip the confirmation prompt
    -q, --quiet          Suppress non-essential output
    -h, --help           Show this help message
    -v, --version        Show version number

${BOLD}WHAT IT REMOVES${NC}
    ${CYAN}.terragrunt-cache/${NC}     Terragrunt module/unit working copies
    ${CYAN}.terraform/${NC}            Terraform init state + provider plugins
    ${CYAN}${LOCKFILE_NAME}${NC}   Provider lockfile (regenerated on next init)

    With ${CYAN}--plugin-cache${NC} it also wipes ${CYAN}\$TF_PLUGIN_CACHE_DIR${NC}, the shared
    provider cache. That cache is used by every project on this machine, so
    every one of them re-downloads its providers on the next init.

${BOLD}TARGETING ONE PROVIDER${NC}
    ${CYAN}--list${NC} prints the cached providers largest first, and ${CYAN}--provider${NC}
    removes just one of them instead of the whole cache:

    ${CYAN}--provider hashicorp/aws${NC}           every cached version
    ${CYAN}--provider hashicorp/aws@6.58.0${NC}    that version only
    ${CYAN}--provider 'hashicorp/*'${NC}           glob over the namespace

    The registry prefix is optional: ${CYAN}hashicorp/aws${NC} and
    ${CYAN}registry.terraform.io/hashicorp/aws${NC} both match.

${BOLD}EXAMPLES${NC}
    # Clean the current directory tree
    $SCRIPT_NAME

    # Clean a specific directory
    $SCRIPT_NAME infra/prod

    # Clean the directory containing a file
    $SCRIPT_NAME infra/prod/main.tf

    # Preview without deleting
    $SCRIPT_NAME --dry-run

    # Inspect the shared provider cache
    $SCRIPT_NAME --list

    # Drop a single misbehaving provider version
    $SCRIPT_NAME --provider hashicorp/aws@6.58.0

    # Full wipe, no prompt
    $SCRIPT_NAME --plugin-cache --yes

${BOLD}WHEN TO USE${NC}
    - "Incompatible provider version" errors on darwin_arm64
    - A provider is no longer used but keeps being installed
    - After changing versions.tf or required_providers
    - init failing with inconsistent state

${BOLD}EXIT CODES${NC}
    0    Success (or nothing to clean)
    1    Error (invalid path, invalid options, etc.)
    2    User cancelled operation
    4    Finished, but some paths could not be removed (permissions)

EOF
}

show_version() {
    echo "$SCRIPT_NAME version $VERSION"
}

# Report the size of a path in KB, 0 when unreadable
# Usage: size_kb "/path/to/dir"
size_kb() {
    local path="$1"
    du -sk "$path" 2>/dev/null | cut -f1 || echo 0
}

# Render a KB count as a human-readable size
# Usage: human_size 4194304
human_size() {
    local kb="$1"

    if [[ "$kb" -ge 1048576 ]]; then
        awk -v k="$kb" 'BEGIN { printf "%.1fGB", k / 1048576 }'
    elif [[ "$kb" -ge 1024 ]]; then
        awk -v k="$kb" 'BEGIN { printf "%.1fMB", k / 1024 }'
    else
        echo "${kb}KB"
    fi
}

# Resolve the target argument to an absolute directory
resolve_target() {
    local target="${1:-$PWD}"

    if [[ -f "$target" ]]; then
        target="$(dirname "$target")"
    fi

    if [[ ! -d "$target" ]]; then
        die "Path does not exist or is not a directory: $target"
    fi

    if [[ ! -r "$target" ]]; then
        die "Path is not readable: $target"
    fi

    (cd "$target" 2>/dev/null && pwd) || die "Path is not accessible: $target"
}

# Warn when the scan root is itself a cache directory. The root is never
# removed (that would delete the caller's working directory), so say so
# instead of silently cleaning only what is below it.
warn_if_inside_cache() {
    local base name
    base="$(basename "$TARGET")"

    for name in "${CACHE_DIRS[@]}"; do
        if [[ "$base" == "$name" ]]; then
            log_warn "Running inside a $name directory — it is not removed itself."
            print_info "Run from the parent directory to remove it."
            return 0
        fi
    done
}

# Collect cache directories under the target.
# -prune stops the descent so nested caches are never listed twice, which
# would double-count sizes and print removals for already-deleted paths.
collect_dirs() {
    local find_args=()
    local name

    for name in "${CACHE_DIRS[@]}"; do
        find_args+=(-name "$name" -o)
    done
    unset 'find_args[${#find_args[@]}-1]'  # drop trailing -o

    local dir size
    while IFS= read -r -d '' dir; do
        # Never queue the scan root itself: running from inside a cache
        # directory would otherwise delete the caller's working directory
        [[ "$dir" == "$TARGET" ]] && continue

        # A symlinked cache is removed as a link, never followed: the target is
        # usually shared storage that other projects still rely on
        if [[ -L "$dir" ]]; then
            size=0
        else
            size="$(size_kb "$dir")"
        fi

        record_size "$dir" "$size"
        KB_FOUND=$((KB_FOUND + size))
        DIRS_FOUND=$((DIRS_FOUND + 1))
        TARGET_DIRS+=("$dir")
    done < <(find "$TARGET" \( -type d -o -type l \) \( "${find_args[@]}" \) -prune -print0 2>/dev/null)
}

# Collect lockfiles under the target, skipping any inside a cache directory
# already queued for removal
collect_files() {
    [[ "$KEEP_LOCKFILE" == "true" ]] && return 0

    local find_args=()
    local name

    for name in "${CACHE_DIRS[@]}"; do
        find_args+=(-name "$name" -o)
    done
    unset 'find_args[${#find_args[@]}-1]'

    local file
    while IFS= read -r -d '' file; do
        FILES_FOUND=$((FILES_FOUND + 1))
        TARGET_FILES+=("$file")
    done < <(find "$TARGET" \( -type d \( "${find_args[@]}" \) -prune \) -o \
        \( -type f -name "$LOCKFILE_NAME" -print0 \) 2>/dev/null)
}

# Resolve the shared provider plugin cache directory, empty when absent
plugin_cache_dir() {
    local cache_dir="${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}"

    [[ -d "$cache_dir" ]] || return 0

    (cd "$cache_dir" 2>/dev/null && pwd) || return 0
}

# Emit every cached provider build as: <kb>\t<registry/namespace/type>\t<version>\t<platform>
# Layout: $TF_PLUGIN_CACHE_DIR/<registry>/<namespace>/<type>/<version>/<platform>/
enumerate_providers() {
    local cache_dir="$1"
    local path relative kb

    while IFS= read -r path; do
        relative="${path#"$cache_dir"/}"

        # Expect exactly registry/namespace/type/version/platform
        [[ "$relative" == */*/*/*/* ]] || continue

        kb="$(size_kb "$path")"
        printf '%s\t%s/%s/%s\t%s\t%s\n' \
            "$kb" \
            "${relative%%/*}" \
            "$(echo "$relative" | cut -d/ -f2)" \
            "$(echo "$relative" | cut -d/ -f3)" \
            "$(echo "$relative" | cut -d/ -f4)" \
            "$(echo "$relative" | cut -d/ -f5)"
    done < <(find "$cache_dir" -mindepth 5 -maxdepth 5 -type d 2>/dev/null | sort)
}

# Print the provider inventory, largest first, then exit
list_providers() {
    local cache_dir
    cache_dir="$(plugin_cache_dir)"

    if [[ -z "$cache_dir" ]]; then
        log_warn "No plugin cache directory found (TF_PLUGIN_CACHE_DIR unset or absent)"
        return 0
    fi

    print_info "Plugin cache: $cache_dir"
    echo ""

    local inventory
    inventory="$(enumerate_providers "$cache_dir")"

    if [[ -z "$inventory" ]]; then
        log_warn "Plugin cache is empty"
        return 0
    fi

    printf "${BOLD}%10s  %-28s %-10s %s${NC}\n" "SIZE" "PROVIDER" "VERSION" "PLATFORM"

    local kb provider version platform total=0 count=0
    while IFS=$'\t' read -r kb provider version platform; do
        # The default registry is implicit; show it only for third-party ones
        printf "%10s  %-28s %-10s %s\n" \
            "$(human_size "$kb")" \
            "${provider#registry.terraform.io/}" \
            "$version" "$platform"
        total=$((total + kb))
        count=$((count + 1))
    done <<< "$(sort -rn <<< "$inventory")"

    echo ""
    print_info "$(human_size "$total") across $count cached provider build(s)"
    print_info "Remove one with: $SCRIPT_NAME --provider <name>[@version]"
}

# Queue provider directories matching PROVIDER_PATTERN.
# Pattern accepts "namespace/type", "registry/namespace/type", an optional
# "@version" suffix, and glob wildcards.
collect_providers() {
    local cache_dir
    cache_dir="$(plugin_cache_dir)"

    if [[ -z "$cache_dir" ]]; then
        die "No plugin cache directory found (TF_PLUGIN_CACHE_DIR unset or absent)"
    fi

    local want_version="${PROVIDER_PATTERN##*@}"
    local want_provider="${PROVIDER_PATTERN%@*}"
    [[ "$PROVIDER_PATTERN" == *@* ]] || want_version=""

    local inventory
    inventory="$(enumerate_providers "$cache_dir")"

    if [[ -z "$inventory" ]]; then
        die "Plugin cache is empty: $cache_dir"
    fi

    local kb provider version platform short path
    local -a seen_versions=()

    while IFS=$'\t' read -r kb provider version platform; do
        # Match against the full registry path and the registry-less short form
        short="${provider#*/}"
        # shellcheck disable=SC2053  # intentional glob match, not literal
        if [[ "$provider" != $want_provider && "$short" != $want_provider ]]; then
            continue
        fi

        if [[ -n "$want_version" ]]; then
            # shellcheck disable=SC2053
            [[ "$version" == $want_version ]] || continue
        fi

        path="${cache_dir}/${provider}/${version}"

        # Refuse anything that escapes the cache root
        if ! is_path_inside "$path" "$cache_dir"; then
            die "Refusing to remove a path outside the plugin cache: $path"
        fi

        # A provider version holds one directory per platform; queue it once
        # but keep accumulating each platform's size into the same entry
        if array_contains "$path" ${seen_versions[@]+"${seen_versions[@]}"}; then
            KB_FOUND=$((KB_FOUND + kb))
            record_size "$path" "$(( $(path_kb "$path") + kb ))"
            continue
        fi

        seen_versions+=("$path")
        record_size "$path" "$kb"
        KB_FOUND=$((KB_FOUND + kb))
        DIRS_FOUND=$((DIRS_FOUND + 1))
        TARGET_DIRS+=("$path")
    done <<< "$inventory"

    if [[ ${#seen_versions[@]} -eq 0 ]]; then
        die "No cached provider matches: $PROVIDER_PATTERN (try --list)"
    fi
}

# Queue the shared provider plugin cache when --plugin-cache is set
collect_plugin_cache() {
    [[ "$CLEAN_PLUGIN_CACHE" != "true" ]] && return 0

    local cache_dir="${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}"

    if [[ ! -d "$cache_dir" ]]; then
        log_debug "Plugin cache directory not present: $cache_dir"
        return 0
    fi

    # An unreadable plugin cache must not abort the run: the per-directory
    # cleanup is still worth doing
    if ! cache_dir="$(cd "$cache_dir" 2>/dev/null && pwd)"; then
        log_warn "Plugin cache is not accessible, skipping it: ${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}"
        return 0
    fi

    # Skip only when an already-queued path covers it, which happens when the
    # cache lives inside a directory the scan matched. Merely sitting under
    # TARGET is not enough: the scan only matches cache-named directories.
    local queued
    for queued in ${TARGET_DIRS[@]+"${TARGET_DIRS[@]}"}; do
        if is_path_inside "$cache_dir" "$queued"; then
            log_debug "Plugin cache already covered by: $queued"
            return 0
        fi
    done

    local size
    size="$(size_kb "$cache_dir")"
    record_size "$cache_dir" "$size"
    KB_FOUND=$((KB_FOUND + size))
    DIRS_FOUND=$((DIRS_FOUND + 1))
    TARGET_DIRS+=("$cache_dir")
}

# Print everything queued for removal
# Arrays are expanded with the ${a[@]+"${a[@]}"} guard because bash 3.2
# (the macOS default) treats an empty array as unbound under `set -u`.
show_plan() {
    local path

    for path in ${TARGET_DIRS[@]+"${TARGET_DIRS[@]}"}; do
        print_info "  $path"
    done

    for path in ${TARGET_FILES[@]+"${TARGET_FILES[@]}"}; do
        print_info "  $path"
    done
}

# Remove every queued path.
# A path that cannot be removed (permissions, in use) must not abort the run:
# under `set -e` a bare rm would strand every remaining path silently, so each
# failure is counted and reported instead.
remove_all() {
    local path

    for path in ${TARGET_DIRS[@]+"${TARGET_DIRS[@]}"}; do
        if rm -rf "$path" 2>/dev/null; then
            KB_REMOVED=$((KB_REMOVED + $(path_kb "$path")))
            [[ "$QUIET" != "true" ]] && print_success "  removed: $path"
        else
            REMOVE_FAILED=$((REMOVE_FAILED + 1))
            log_warn "  could not remove: $path"
        fi
    done

    for path in ${TARGET_FILES[@]+"${TARGET_FILES[@]}"}; do
        if rm -f "$path" 2>/dev/null; then
            [[ "$QUIET" != "true" ]] && print_success "  removed: $path"
        else
            REMOVE_FAILED=$((REMOVE_FAILED + 1))
            log_warn "  could not remove: $path"
        fi
    done

    return 0
}

# ==============================================================================
# Main Logic
# ==============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -p|--plugin-cache)
                CLEAN_PLUGIN_CACHE=true
                shift
                ;;
            -L|--list)
                LIST_PROVIDERS=true
                shift
                ;;
            -P|--provider)
                [[ $# -ge 2 ]] || die "--provider requires a value (e.g. hashicorp/aws or hashicorp/aws@6.58.0)"
                PROVIDER_PATTERN="$2"
                shift 2
                ;;
            -l|--keep-lockfile)
                KEEP_LOCKFILE=true
                shift
                ;;
            -y|--yes)
                ASSUME_YES=true
                shift
                ;;
            -q|--quiet)
                QUIET=true
                LOG_QUIET=true
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            -v|--version)
                show_version
                exit 0
                ;;
            -*)
                die "Unknown option: $1. Use --help for usage."
                ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"
                else
                    die "Unexpected argument: $1. Use --help for usage."
                fi
                shift
                ;;
        esac
    done
}

main() {
    parse_args "$@"

    if [[ -n "$PROVIDER_PATTERN" && "$CLEAN_PLUGIN_CACHE" == "true" ]]; then
        die "--provider and --plugin-cache are mutually exclusive: one purges a single provider, the other wipes the whole cache."
    fi

    if [[ "$QUIET" != "true" ]]; then
        print_info "Terragrunt Cache Clean v${VERSION}"
        echo ""
    fi

    if [[ "$LIST_PROVIDERS" == "true" ]]; then
        list_providers
        exit 0
    fi

    if [[ -n "$PROVIDER_PATTERN" ]]; then
        # Targets a specific provider in the shared cache, so the per-directory
        # scan does not apply
        if [[ -n "$TARGET" ]]; then
            die "--provider operates on the shared plugin cache; drop the PATH argument."
        fi
        log_info "Matching provider: $PROVIDER_PATTERN"
        collect_providers
    else
        TARGET="$(resolve_target "$TARGET")"

        log_info "Scanning: $TARGET"
        warn_if_inside_cache

        collect_dirs
        collect_files
        collect_plugin_cache
    fi

    if [[ "$DIRS_FOUND" -eq 0 && "$FILES_FOUND" -eq 0 ]]; then
        log_success "Nothing to clean — the cache is already empty"
        exit 0
    fi

    if [[ "$QUIET" != "true" ]]; then
        echo ""
        if [[ -n "$PROVIDER_PATTERN" ]]; then
            print_info "$DIRS_FOUND provider version(s), $(human_size "$KB_FOUND") to free"
        else
            print_info "$DIRS_FOUND directory(ies), $FILES_FOUND lockfile(s), $(human_size "$KB_FOUND") to free"
        fi
        echo ""
        show_plan
        echo ""
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        # The plan is the whole point of a dry run, so print it even when quiet
        if [[ "$QUIET" == "true" ]]; then
            show_plan
        fi
        log_warn "Dry run mode - nothing was removed"
        exit 0
    fi

    if [[ "$CLEAN_PLUGIN_CACHE" == "true" ]]; then
        log_warn "The shared plugin cache is included — every project on this machine re-downloads its providers"
    fi

    if [[ "$ASSUME_YES" != "true" ]]; then
        if ! confirm "Remove the paths listed above?" "n"; then
            log_warn "Cancelled by user"
            exit 2
        fi
        echo ""
    fi

    remove_all

    local removed_dirs=$((DIRS_FOUND - REMOVE_FAILED))
    [[ $removed_dirs -lt 0 ]] && removed_dirs=0

    [[ "$QUIET" != "true" ]] && echo ""

    if [[ -n "$PROVIDER_PATTERN" ]]; then
        log_success "Freed $(human_size "$KB_REMOVED") across $removed_dirs provider version(s)"
        [[ "$QUIET" != "true" ]] && print_info "The next 'terragrunt init' will re-download only what it needs"
    else
        log_success "Freed $(human_size "$KB_REMOVED") across $removed_dirs directory(ies) and $FILES_FOUND lockfile(s)"
        [[ "$QUIET" != "true" ]] && print_info "The next 'terragrunt init' will download the providers from scratch"
    fi

    if [[ "$REMOVE_FAILED" -gt 0 ]]; then
        log_error "$REMOVE_FAILED path(s) could not be removed — check permissions"
        exit 4
    fi

    return 0
}

# ==============================================================================
# Entry Point
# ==============================================================================

main "$@"
