#!/usr/bin/env bash
# VPS Memory Manager
# Ubuntu / Debian
# Manage Disk Swap, ZRAM and Kernel Memory Parameters
#
# v3.0: ZRAM first (priority 100), disk swap last (priority 10).
# Automatic defaults by RAM/CPU, safety checks before swapoff, rollback
# on failure, btrfs/overlayfs/container handling, exact fstab marker
# matching, uninstall/restore, and input-validation fixes.
#
# Testing without touching the system:
#   RAM_SH_DRY_RUN=1 RAM_SH_FAKE_RAM_MB=2048 RAM_SH_FAKE_CPUS=2 bash Ram.sh
# Dry-run shows the menu and the full plan, then exits before any change.
# RAM_SH_FAKE_DISK_MB can also fake free disk space in dry-run.

set -Eeuo pipefail
IFS=$'\n\t'

VERSION="3.0"
SWAPFILE="/swapfile"
FSTAB="/etc/fstab"
SYSCTL_FILE="/etc/sysctl.d/99-vps-memory-manager.conf"
ZRAM_CONFIG="/etc/default/zramswap"
BACKUP_DIR="/root/vps-memory-backup-$(date +%Y%m%d-%H%M%S)"
SWAP_MARKER="# VPS_MEMORY_MANAGER_SWAP"
# The exact fstab line this script manages. Marker checks and deletion
# match this whole line only, never any line that merely mentions the marker.
MANAGED_FSTAB_LINE="$SWAPFILE none swap sw,pri=10 0 0 $SWAP_MARKER"
# Temporary paths used while replacing the swapfile. The old managed file is
# kept (moved aside) until the new configuration is fully active, so a
# failure can roll back to it. Both are removed on success.
TMP_SWAPFILE="${SWAPFILE}.new.$$"
OLD_SWAP_BACKUP="${SWAPFILE}.old.$$"
DISK_RESERVE_MB=1024
DRY_RUN="${RAM_SH_DRY_RUN:-0}"
# When run as `curl ... | bash`, stdin is the script itself, so menu
# answers must be read from the terminal. RAM_SH_USE_STDIN=1 forces
# stdin (used by automated tests that pipe answers in).
INPUT="/dev/stdin"
if [[ "${RAM_SH_USE_STDIN:-0}" != "1" && ! -t 0 && -r /dev/tty ]]; then
    INPUT="/dev/tty"
fi

# State recorded before applying changes, used by rollback.
ROLLBACK_ARMED=0
IN_ROLLBACK=0
PREV_MANAGED_ACTIVE=0
PREV_MANAGED_FILE_EXISTED=0
PREV_ZRAM_ACTIVE=0
PREV_ZRAM_ENABLED=0
PREV_FSTAB_EXISTED=0
PREV_SYSCTL_EXISTED=0
PREV_ZRAM_CONFIG_EXISTED=0
PREV_ACTIVE_SWAP=""        # lines of "NAME PRIO" for every active swap area
PREV_SWAPPINESS=""
PREV_CACHE_PRESSURE=""
PREV_OVERCOMMIT=""
PREV_OVERCOMMIT_RATIO=""
PREV_WATERMARK=""

# -------------------- Helpers --------------------

# Rollback is defined further down; error() calls it when armed.
do_rollback() { :; }

error() {
    echo
    echo "[ERROR] $*" >&2
    # If changes have already started, try to restore the previous state.
    # Before that point (including user cancellation at the confirmation
    # prompt) nothing has been changed, so no rollback runs.
    if (( ROLLBACK_ARMED )) && (( ! IN_ROLLBACK )); then
        ROLLBACK_ARMED=0
        trap - ERR
        do_rollback || true
    fi
    exit 1
}

info() {
    echo "[INFO] $*"
}

warn() {
    echo "[WARNING] $*"
}

ask_number() {
    local prompt="$1"
    local default="$2"
    local min="$3"
    local max="$4"
    local value numeric

    while true; do
        if ! read -rp "$prompt [$default]: " value < "$INPUT"; then
            echo
            error "No input received. Cancelled."
        fi
        value="${value:-$default}"

        # Reject absurdly long input before doing arithmetic on it, and use
        # 10# so values like 08 and 09 are decimal, not invalid octal.
        if [[ "$value" =~ ^[0-9]+$ ]] && (( ${#value} <= 9 )); then
            numeric=$((10#$value))
            if (( numeric >= min && numeric <= max )); then
                REPLY="$numeric"
                return
            fi
        fi

        echo "Enter a number between $min and $max."
    done
}

ask_yes_no() {
    local prompt="$1"
    local default="${2:-N}"
    local answer

    if ! read -rp "$prompt [$default]: " answer < "$INPUT"; then
        echo
        error "No input received. Cancelled."
    fi
    answer="${answer:-$default}"
    answer="${answer,,}"    # lower-case: accept y / Y / yes / YES

    [[ "$answer" == "y" || "$answer" == "yes" ]]
}

show_status() {
    echo
    echo "========== MEMORY STATUS =========="
    free -h
    echo
    echo "========== ACTIVE SWAP =========="
    swapon --show || true
    echo
    echo "========== ZRAM =========="
    if command -v zramctl >/dev/null 2>&1; then
        zramctl || true
    else
        echo "zramctl not installed"
    fi
    echo
    echo "========== KERNEL SETTINGS =========="
    sysctl vm.swappiness vm.vfs_cache_pressure \
        vm.overcommit_memory vm.overcommit_ratio \
        vm.watermark_scale_factor 2>/dev/null || true
    echo
    echo "Priorities: higher PRIO is used first."
    echo "This script sets ZRAM PRIO 100 and disk swap PRIO 10,"
    echo "so ZRAM fills first and disk swap is the last stage."
    echo "===================================="
}

backup_file() {
    local file="$1"

    if [[ -f "$file" ]]; then
        mkdir -p "$BACKUP_DIR"
        cp -a "$file" "$BACKUP_DIR/"
    fi
}

meminfo_kb() {
    awk -v key="$1:" '$1 == key {print $2; exit}' /proc/meminfo
}

is_swap_active() {
    swapon --noheadings --raw --show=NAME 2>/dev/null |
        grep -Fxq "$1"
}

# Exact-line check for the fstab entry this script manages.
has_managed_fstab_entry() {
    [[ -f "$FSTAB" ]] && grep -Fxq "$MANAGED_FSTAB_LINE" "$FSTAB"
}

# Swap entries in fstab that this script does NOT manage. They are never
# deleted; they will simply become active again after a reboot.
list_unmanaged_fstab_swap() {
    [[ -f "$FSTAB" ]] || return 0
    awk -v managed="$MANAGED_FSTAB_LINE" \
        '$1 !~ /^#/ && NF >= 3 && $3 == "swap" && $0 != managed {print}' \
        "$FSTAB"
}

warn_unmanaged_fstab_swap() {
    local entries
    entries="$(list_unmanaged_fstab_swap)"
    if [[ -n "$entries" ]]; then
        warn "These swap entries in $FSTAB are NOT managed by this script"
        warn "and will NOT be removed. They will become active again"
        warn "after a reboot. Remove them manually if that is not wanted:"
        echo "$entries" | sed 's/^/    /'
    fi
}

# Active swap areas other than the managed swapfile (partitions, swapfiles
# from other tools, systemd-zram-generator devices, ...). This script
# leaves them untouched, so "only" in the menu is not absolute.
warn_unmanaged_active_swap() {
    local others
    others="$(swapon --noheadings --raw --show=NAME 2>/dev/null |
        grep -Fxv "$SWAPFILE" || true)"
    warn "Note: swap areas not managed by this script (for example swap"
    warn "partitions or a systemd-zram-generator device) are left"
    warn "untouched, so this mode may not be the only swap on the system."
    if [[ -n "$others" ]]; then
        echo "Currently active swap areas besides $SWAPFILE:"
        echo "$others" | sed 's/^/    /'
        if [[ "${MODE:-}" == "1" ]]; then
            echo "(A ZRAM device from the zramswap service, if listed,"
            echo "will be disabled in this mode; other areas stay.)"
        fi
    fi
}

# Refuse to swapoff when the swapped-out data would not fit back into RAM.
# Used data plus a safety margin (256 MB or 10% of RAM, whichever is
# larger) must fit in MemAvailable, otherwise the kernel may OOM-kill
# processes while swapping in.
check_swapoff_safety() {
    local used_kb="$1"
    local label="$2"
    local mem_available_kb mem_total_kb margin_kb

    mem_available_kb="$(meminfo_kb MemAvailable)"
    mem_total_kb="$(meminfo_kb MemTotal)"
    margin_kb=$((256 * 1024))
    if (( mem_total_kb / 10 > margin_kb )); then
        margin_kb=$((mem_total_kb / 10))
    fi

    if (( used_kb + margin_kb > mem_available_kb )); then
        error "Unsafe to disable $label: $((used_kb / 1024)) MB of swap is in use, but only $((mem_available_kb / 1024)) MB of RAM is available (keeping a $((margin_kb / 1024)) MB safety margin). Swapping it back in could trigger the OOM killer. Free memory (close applications) or add RAM, then try again. Nothing was changed by this check."
    fi

    info "Swapoff safety check passed for $label: $((used_kb / 1024)) MB in use, $((mem_available_kb / 1024)) MB RAM available."
}

# USED bytes of one active swap area, as KB (0 if not active).
swap_area_used_kb() {
    local used_bytes
    used_bytes="$(swapon --noheadings --raw --bytes --show=NAME,USED \
        2>/dev/null | awk -v name="$1" '$1 == name {print $2; exit}')"
    echo $(( ${used_bytes:-0} / 1024 ))
}

# True when the managed swapfile is already active at the requested size
# with the correct fstab line, so recreating it would be pointless.
managed_swap_already_correct() {
    local size_bytes
    [[ -f "$SWAPFILE" ]] || return 1
    has_managed_fstab_entry || return 1
    is_swap_active "$SWAPFILE" || return 1
    size_bytes="$(stat -c %s "$SWAPFILE")"
    (( size_bytes == SWAP_MB * 1024 * 1024 ))
}

managed_swap_priority() {
    swapon --noheadings --raw --show=NAME,PRIO 2>/dev/null |
        awk -v name="$SWAPFILE" '$1 == name {print $2; exit}'
}

# Validate the chosen ZRAM algorithm against the kernel, when the zram
# device already exists. Maps lzo -> lzo-rle when only lzo-rle is offered.
validate_zram_algorithm() {
    (( DRY_RUN )) && return 0
    local quiet="${1:-0}"
    local comp_file="/sys/block/zram0/comp_algorithm"
    local available

    if [[ ! -r "$comp_file" ]]; then
        if (( ! quiet )); then
            info "zram0 is not loaded yet, so the compression algorithm"
            info "cannot be validated against the kernel in advance."
        fi
        return 0
    fi

    available="$(tr -d '[]' < "$comp_file")"

    case " $available " in
        *" $ALGO "*) return 0 ;;
    esac

    if [[ "$ALGO" == "lzo" ]]; then
        case " $available " in
            *" lzo-rle "*)
                info "Kernel offers lzo-rle instead of lzo; using lzo-rle."
                ALGO="lzo-rle"
                return 0
                ;;
        esac
    fi

    error "Compression algorithm '$ALGO' is not supported by this kernel. Available algorithms: $available"
}

# Checks that must pass before any destructive step in ZRAM modes.
check_zram_prereqs() {
    (( DRY_RUN )) && return 0
    command -v systemctl >/dev/null 2>&1 ||
        error "systemctl not found; ZRAM modes require systemd."
    [[ -d /run/systemd/system ]] ||
        error "systemd does not appear to be running (/run/systemd/system missing); ZRAM modes require systemd."
    if ! command -v zramswap >/dev/null 2>&1; then
        command -v apt-get >/dev/null 2>&1 ||
            error "zram-tools is not installed and apt-get was not found to install it."
    fi
}

# Install zram-tools and validate everything BEFORE existing swap is
# touched, so a failed install cannot leave the machine with no swap.
preflight_zram() {
    check_zram_prereqs
    validate_zram_algorithm

    if ! command -v zramswap >/dev/null 2>&1; then
        info "Installing zram-tools..."
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y zram-tools
        hash -r
        command -v zramswap >/dev/null 2>&1 ||
            error "zram-tools installation did not provide the zramswap command."
    fi

    validate_zram_algorithm
}

# Refuse swapfile work inside a container / on overlayfs.
check_not_container() {
    (( DRY_RUN )) && return 0
    case "$ROOT_FS_TYPE" in
        *overlay*)
            error "The root filesystem is overlayfs (typical in a container), where swapfiles do not work. Run this on the host / a real VPS filesystem instead. Nothing was changed."
            ;;
    esac
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local virt
        virt="$(systemd-detect-virt --container 2>/dev/null || true)"
        if [[ -n "$virt" && "$virt" != "none" ]]; then
            error "This looks like a container ($virt). Swap and ZRAM must be configured on the host, not inside a container. Nothing was changed."
        fi
    fi
}

# Automatic defaults by RAM and CPU count (agreed table).
# Sets RECOMMENDED_ZRAM_MB, RECOMMENDED_SWAP, RECOMMENDED_ALGO.
compute_defaults() {
    local ram="$1" cpus="$2"
    if (( ram <= 768 )); then
        RECOMMENDED_ZRAM_MB=512; RECOMMENDED_ALGO="lz4"; RECOMMENDED_SWAP=1536
    elif (( ram <= 1536 )); then
        RECOMMENDED_SWAP=2048
        if (( cpus <= 1 )); then RECOMMENDED_ZRAM_MB=1536; RECOMMENDED_ALGO="lz4"
        else RECOMMENDED_ZRAM_MB=2048; RECOMMENDED_ALGO="zstd"; fi
    elif (( ram <= 2560 )); then
        RECOMMENDED_SWAP=2048
        if (( cpus <= 1 )); then RECOMMENDED_ZRAM_MB=3072; RECOMMENDED_ALGO="lz4"
        else RECOMMENDED_ZRAM_MB=4096; RECOMMENDED_ALGO="zstd"; fi
    elif (( ram <= 3584 )); then
        RECOMMENDED_SWAP=3072
        if (( cpus <= 1 )); then RECOMMENDED_ZRAM_MB=4608; RECOMMENDED_ALGO="lz4"
        else RECOMMENDED_ZRAM_MB=6144; RECOMMENDED_ALGO="zstd"; fi
    elif (( ram <= 4608 )); then
        RECOMMENDED_SWAP=4096
        if (( cpus <= 1 )); then RECOMMENDED_ZRAM_MB=6144; RECOMMENDED_ALGO="lz4"
        else RECOMMENDED_ZRAM_MB=8192; RECOMMENDED_ALGO="zstd"; fi
    else
        # Outside the table: 150% ZRAM on 1 CPU, 200% with more CPUs,
        # disk swap equal to RAM, capped at 8 GB.
        if (( cpus <= 1 )); then
            RECOMMENDED_ZRAM_MB=$((ram * 3 / 2)); RECOMMENDED_ALGO="lz4"
        else
            RECOMMENDED_ZRAM_MB=$((ram * 2)); RECOMMENDED_ALGO="zstd"
        fi
        RECOMMENDED_SWAP=$ram
        (( RECOMMENDED_SWAP > 8192 )) && RECOMMENDED_SWAP=8192
    fi
    RECOMMENDED_ZRAM=$((RECOMMENDED_ZRAM_MB * 100 / ram))
}

# -------------------- Root and OS checks --------------------

if (( ! DRY_RUN )); then
    [[ "$EUID" -eq 0 ]] || error "Run as root: sudo bash $0"
fi

[[ -r /etc/os-release ]] || error "Cannot identify operating system."

# Parse ID from /etc/os-release without sourcing (executing) it.
OS_ID="$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2; exit}' \
    /etc/os-release)"

case "$OS_ID" in
    ubuntu|debian) ;;
    *) warn "This script is designed for Ubuntu and Debian." ;;
esac

for cmd in free swapon swapoff sysctl awk sed grep df mkswap stat tail nproc; do
    command -v "$cmd" >/dev/null 2>&1 ||
        error "Required command missing: $cmd"
done

RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
CPU_COUNT="$(nproc 2>/dev/null || echo 1)"
if (( DRY_RUN )); then
    RAM_MB="${RAM_SH_FAKE_RAM_MB:-$RAM_MB}"
    CPU_COUNT="${RAM_SH_FAKE_CPUS:-$CPU_COUNT}"
fi

(( RAM_MB > 0 )) || error "Cannot detect physical RAM."
[[ "$CPU_COUNT" =~ ^[0-9]+$ ]] && (( CPU_COUNT >= 1 )) || CPU_COUNT=1

DISK_AVAILABLE_MB=$(df -Pm / | awk 'NR==2 {print $4}')
if (( DRY_RUN )) && [[ -n "${RAM_SH_FAKE_DISK_MB:-}" ]]; then
    DISK_AVAILABLE_MB="$RAM_SH_FAKE_DISK_MB"
fi
ROOT_FS_TYPE="$(stat -f -c %T / 2>/dev/null || echo unknown)"

compute_defaults "$RAM_MB" "$CPU_COUNT"


remove_managed_fstab_entry() {
    if [[ -f "$FSTAB" ]]; then
        sed -i "\|^${MANAGED_FSTAB_LINE}\$|d" "$FSTAB"
    fi
}

disable_zram_service() {
    if ! command -v systemctl >/dev/null 2>&1 ||
       [[ ! -d /run/systemd/system ]]; then
        warn "systemd is not running; cannot disable zramswap.service."
        return 0
    fi
    if systemctl cat zramswap.service >/dev/null 2>&1; then
        systemctl disable --now zramswap.service
    fi
}

# -------------------- Main menu --------------------

clear || true

echo "=========================================="
echo "       VPS MEMORY MANAGER v$VERSION"
echo "=========================================="
echo
echo "Detected RAM: ${RAM_MB} MB"
echo "Detected CPUs: ${CPU_COUNT}"
echo "Available disk space: ${DISK_AVAILABLE_MB} MB"
echo "Suggested ZRAM: ${RECOMMENDED_ZRAM_MB} MB (${RECOMMENDED_ZRAM}% of RAM, $RECOMMENDED_ALGO, priority 100 - used first)"
echo "Suggested disk swap: ${RECOMMENDED_SWAP} MB (priority 10 - last stage)"
if (( DRY_RUN )); then
    echo
    echo "[DRY RUN] Nothing will be changed on this system."
fi
echo
free -h
echo
echo "Choose memory configuration:"
echo
echo "1) Disk Swap only"
echo "   Use disk as additional virtual memory."
echo
echo "2) ZRAM only"
echo "   Compressed RAM-based swap; no disk swap."
echo
echo "3) ZRAM + Disk Swap"
echo "   ZRAM first, disk swap as backup."
echo
echo "4) Disable all active Swap and ZRAM"
echo "   Disables active swap areas and zramswap service."
echo "   Kernel tuning is left unchanged in this mode."
echo
echo "5) Show current status"
echo "   RAM, active swap with priorities, ZRAM and kernel settings."
echo
echo "6) Uninstall / restore"
echo "   Remove everything this script manages, or restore the"
echo "   configuration files from the latest backup."
echo
echo "7) Exit"
echo

if ! read -rp "Select [3]: " MODE < "$INPUT"; then
    echo
    error "No input received. Cancelled."
fi
MODE="${MODE:-3}"

case "$MODE" in
    1|2|3|4|5|6|7) ;;
    *) error "Invalid menu selection." ;;
esac

if [[ "$MODE" == "7" ]]; then
    exit 0
fi

if [[ "$MODE" == "5" ]]; then
    show_status
    exit 0
fi

if [[ "$MODE" == "6" ]]; then
    echo
    echo "UNINSTALL / RESTORE"
    echo "-------------------"
    echo "1) Uninstall: disable managed ZRAM and disk swap, remove the"
    echo "   managed swapfile, its fstab entry, the ZRAM config and the"
    echo "   sysctl file. Swap areas not managed by this script stay."
    echo "2) Restore: copy fstab, sysctl and ZRAM config back from the"
    echo "   latest backup directory, then re-apply the sysctl file."
    echo "   The swapfile itself is not backed up; recreate it with"
    echo "   mode 1 or 3 if needed."
    if ! read -rp "Select [1]: " UR_CHOICE < "$INPUT"; then
        echo; error "No input received. Cancelled."
    fi
    UR_CHOICE="${UR_CHOICE:-1}"
    if (( DRY_RUN )); then
        echo "[DRY RUN] Would run uninstall/restore choice $UR_CHOICE. Nothing changed."
        exit 0
    fi
    case "$UR_CHOICE" in
        1)
            ask_yes_no "Uninstall everything managed by this script?" "N" ||
                error "Cancelled by user."
            SWAP_USED_KB=$(( $(meminfo_kb SwapTotal) - $(meminfo_kb SwapFree) ))
            check_swapoff_safety "$SWAP_USED_KB" "all active swap"
            disable_zram_service
            if is_swap_active "$SWAPFILE"; then swapoff "$SWAPFILE"; fi
            remove_managed_fstab_entry
            rm -f "$SWAPFILE" "$ZRAM_CONFIG" "$SYSCTL_FILE"
            warn_unmanaged_fstab_swap
            info "Uninstalled. Kernel values already loaded stay until reboot"
            info "or until you change them with sysctl."
            show_status
            ;;
        2)
            LATEST_BACKUP="$(ls -dt /root/vps-memory-backup-* 2>/dev/null | head -1 || true)"
            [[ -n "$LATEST_BACKUP" ]] ||
                error "No backup directory found under /root."
            ask_yes_no "Restore config files from $LATEST_BACKUP?" "N" ||
                error "Cancelled by user."
            for f in fstab 99-vps-memory-manager.conf zramswap; do
                [[ -f "$LATEST_BACKUP/$f" ]] || continue
                case "$f" in
                    fstab) cp -a "$LATEST_BACKUP/$f" "$FSTAB" ;;
                    99-*) cp -a "$LATEST_BACKUP/$f" "$SYSCTL_FILE" ;;
                    zramswap) cp -a "$LATEST_BACKUP/$f" "$ZRAM_CONFIG" ;;
                esac
                info "Restored $f"
            done
            [[ -f "$SYSCTL_FILE" ]] && sysctl -p "$SYSCTL_FILE" || true
            info "Restore done. Recreate swap with mode 1 or 3 if needed."
            show_status
            ;;
        *) error "Invalid selection." ;;
    esac
    exit 0
fi

# Fail fast, before any prompts or changes, if ZRAM modes cannot work here.
if [[ "$MODE" == "2" || "$MODE" == "3" ]]; then
    check_zram_prereqs
fi

# -------------------- Configuration selection --------------------

SWAP_MB=0
ZRAM_PERCENT=0
ALGO="lz4"
ZRAM_MB=0
SWAPPINESS=""
WATERMARK=""
CACHE_PRESSURE=""
OVERCOMMIT=""
OVERCOMMIT_RATIO=""

if [[ "$MODE" == "1" || "$MODE" == "3" ]]; then

    echo
    echo "DISK SWAP CONFIGURATION"
    echo "-----------------------"
    echo "Disk swap is slower than RAM."
    echo "It can help prevent OOM when memory is exhausted."
    echo
    echo "Suggested for ${RAM_MB} MB RAM / ${CPU_COUNT} CPU: ${RECOMMENDED_SWAP} MB"
    echo "Press Enter to keep the suggested size, or type your own."
    echo "Priority 10: used only after ZRAM is full (last stage)."

    ask_number "Disk swap size in MB" \
        "$RECOMMENDED_SWAP" 128 1048576

    SWAP_MB="$REPLY"

    check_not_container
    if (( ! DRY_RUN )) && managed_swap_already_correct; then
        info "$SWAPFILE is already active at ${SWAP_MB} MB with the"
        info "correct fstab entry; it will not be recreated."
    else
        if (( ! DRY_RUN )); then
            DISK_AVAILABLE_MB=$(df -Pm / | awk 'NR==2 {print $4}')
        fi
        if (( SWAP_MB > DISK_AVAILABLE_MB - DISK_RESERVE_MB )); then
            error "Not enough available disk space: ${DISK_AVAILABLE_MB} MB free, swapfile needs ${SWAP_MB} MB plus a ${DISK_RESERVE_MB} MB reserve."
        fi
    fi
fi

if [[ "$MODE" == "2" || "$MODE" == "3" ]]; then

    echo
    echo "ZRAM CONFIGURATION"
    echo "------------------"
    echo "ZRAM compresses memory and exposes it as swap."
    echo "Its configured size is a logical maximum,"
    echo "not the amount of physical RAM it immediately consumes."
    echo
    echo "Suggested for ${RAM_MB} MB RAM / ${CPU_COUNT} CPU:"
    echo "  ${RECOMMENDED_ZRAM_MB} MB (${RECOMMENDED_ZRAM}% of RAM), algorithm $RECOMMENDED_ALGO"
    echo "Press Enter to keep the suggested size, or type your own in MB."
    echo "Larger ZRAM gives more virtual memory but uses more CPU when full."
    echo "Priority 100: ZRAM is always used before disk swap."

    ask_number "ZRAM size in MB" \
        "$RECOMMENDED_ZRAM_MB" 64 $((RAM_MB * 2))

    ZRAM_MB="$REPLY"
    ZRAM_PERCENT=$((ZRAM_MB * 100 / RAM_MB))

    echo
    echo "Compression algorithm:"
    echo "1) lz4  - fast, low CPU overhead (best for 1 CPU)"
    echo "2) zstd - better compression, more CPU (best for 2+ CPUs)"
    echo "3) lzo  - compatibility option"
    case "$RECOMMENDED_ALGO" in
        lz4) DEFAULT_ALGO_CHOICE=1 ;;
        zstd) DEFAULT_ALGO_CHOICE=2 ;;
        *) DEFAULT_ALGO_CHOICE=3 ;;
    esac
    echo "Press Enter to keep the suggested algorithm: $RECOMMENDED_ALGO"

    if ! read -rp "Algorithm [$DEFAULT_ALGO_CHOICE]: " ALGO_CHOICE < "$INPUT"; then
        echo
        error "No input received. Cancelled."
    fi
    ALGO_CHOICE="${ALGO_CHOICE:-$DEFAULT_ALGO_CHOICE}"

    case "$ALGO_CHOICE" in
        1) ALGO="lz4" ;;
        2) ALGO="zstd" ;;
        3) ALGO="lzo" ;;
        *) error "Invalid compression algorithm." ;;
    esac

    # Error out now, before anything is changed, if the kernel clearly
    # does not offer this algorithm.
    validate_zram_algorithm 1
fi

# -------------------- Kernel tuning --------------------
# Mode 4 only disables swap; it must not ask about or write kernel tuning.

if [[ "$MODE" != "4" ]]; then

    echo
    echo "KERNEL MEMORY PARAMETERS"
    echo "------------------------"

    echo
    echo "1) vm.swappiness (0-200)"
    echo "How eagerly the kernel swaps. It is not a percentage of RAM."
    echo "10 = swap only when RAM is nearly 100% full (chosen default)."
    echo "Then ZRAM is used first, disk swap last, by priority."
    echo "Press Enter to keep 10, or type your own value."
    ask_number "Swappiness" 10 0 200
    SWAPPINESS="$REPLY"

    echo
    echo "2) vm.vfs_cache_pressure (1-1000)"
    echo "How fast filesystem caches are reclaimed."
    echo "50 = keep caches longer, less disk reading (chosen default)."
    echo "100 = Linux default. Press Enter to keep 50."
    ask_number "VFS cache pressure" 50 1 1000
    CACHE_PRESSURE="$REPLY"

    echo
    echo "3) vm.overcommit_memory (0, 1 or 2)"
    echo "0 = kernel heuristic. 1 = always allow overcommit (chosen"
    echo "default; programs may be OOM-killed if RAM truly runs out)."
    echo "2 = strict accounting, can make programs fail to start."
    echo "Press Enter to keep 1."
    if ! read -rp "Overcommit mode [1]: " OVERCOMMIT < "$INPUT"; then
        echo
        error "No input received. Cancelled."
    fi
    OVERCOMMIT="${OVERCOMMIT:-1}"
    [[ "$OVERCOMMIT" =~ ^[012]$ ]] ||
        error "Invalid overcommit mode."
    if [[ "$OVERCOMMIT" == "1" ]]; then
        warn "overcommit_memory=1: the kernel always promises memory."
        warn "If RAM + ZRAM + disk swap all fill up, the OOM killer"
        warn "will kill a process. This is the setting you selected."
    fi
    if [[ "$OVERCOMMIT" == "2" ]]; then
        warn "vm.overcommit_memory=2 is strict accounting: allocations"
        warn "beyond swap + overcommit_ratio% of RAM are refused."
        echo "vm.overcommit_ratio: percentage of RAM counted in that limit."
        echo "Press Enter to keep 50."
        ask_number "Overcommit ratio" 50 0 100
        OVERCOMMIT_RATIO="$REPLY"
    fi

    echo
    echo "4) vm.watermark_scale_factor (1-1000)"
    echo "How early the kernel starts freeing memory under pressure."
    echo "125 = start earlier than the Linux default of 10, so memory"
    echo "pressure is handled smoothly (chosen default)."
    echo "Press Enter to keep 125."
    ask_number "Watermark scale factor" 125 1 1000
    WATERMARK="$REPLY"

    # -------------------- Priority --------------------

    echo
    echo "SWAP PRIORITIES"
    echo "---------------"
    if [[ "$MODE" == "2" || "$MODE" == "3" ]]; then
        echo "ZRAM priority: 100 (preferred)"
    fi
    if [[ "$MODE" == "1" || "$MODE" == "3" ]]; then
        echo "Disk swap priority: 10 (fallback, applied immediately)"
    fi
    echo
    echo "Higher priority means the kernel prefers that swap area."
fi

# Mode 4: check up front that disabling swap is safe, and be explicit
# about unmanaged fstab entries that will return after reboot.
if [[ "$MODE" == "4" ]] && (( ! DRY_RUN )); then
    SWAP_USED_KB=$(( $(meminfo_kb SwapTotal) - $(meminfo_kb SwapFree) ))
    check_swapoff_safety "$SWAP_USED_KB" "all active swap"
    warn_unmanaged_fstab_swap
fi

# Modes 1 and 2 claim "only"; warn that unmanaged areas stay untouched.
if [[ "$MODE" == "1" || "$MODE" == "2" ]]; then
    echo
    warn_unmanaged_active_swap
fi

# -------------------- Confirmation --------------------

echo
echo "=========================================="
echo "         CONFIGURATION SUMMARY"
echo "=========================================="

case "$MODE" in
    1) echo "Mode: Disk Swap only" ;;
    2) echo "Mode: ZRAM only" ;;
    3) echo "Mode: ZRAM + Disk Swap" ;;
    4) echo "Mode: Disable active Swap and ZRAM" ;;
esac

if [[ "$MODE" == "1" || "$MODE" == "3" ]]; then
    echo "Disk swap: ${SWAP_MB} MB"
fi

if [[ "$MODE" == "2" || "$MODE" == "3" ]]; then
    echo "ZRAM: ${ZRAM_MB} MB (${ZRAM_PERCENT}% of RAM)"
    echo "Algorithm: $ALGO"
fi

if [[ "$MODE" != "4" ]]; then
    echo "Swappiness: $SWAPPINESS"
    echo "VFS cache pressure: $CACHE_PRESSURE"
    echo "Overcommit: $OVERCOMMIT"
    echo "Watermark scale factor: $WATERMARK"
    if [[ "$OVERCOMMIT" == "2" ]]; then
        echo "Overcommit ratio: $OVERCOMMIT_RATIO"
    fi
else
    echo "Kernel tuning: unchanged (no sysctl settings will be written)"
    echo "Managed fstab entry and $SWAPFILE: removed"
    echo "Unmanaged swap entries in fstab: left in place (see warning above)"
fi

echo
echo "Backup directory: $BACKUP_DIR"
echo

# Cancellation here happens before anything is changed and before the
# rollback trap is armed, so cancelling never triggers a rollback.
ask_yes_no "Apply this configuration? (yes/no, Enter = no)" "N" ||
    error "Cancelled by user."

if (( DRY_RUN )); then
    echo
    echo "[DRY RUN] Plan only - nothing was changed on this system."
    echo "[DRY RUN] Mode $MODE, RAM ${RAM_MB} MB, CPUs ${CPU_COUNT}, ZRAM ${ZRAM_MB} MB $ALGO prio 100, disk swap ${SWAP_MB} MB prio 10, swappiness ${SWAPPINESS:-unchanged}, cache_pressure ${CACHE_PRESSURE:-unchanged}, overcommit ${OVERCOMMIT:-unchanged}, watermark ${WATERMARK:-unchanged}."
    exit 0
fi

# -------------------- Record previous state and back up --------------------

[[ -f "$FSTAB" ]] && PREV_FSTAB_EXISTED=1
[[ -f "$SYSCTL_FILE" ]] && PREV_SYSCTL_EXISTED=1
[[ -f "$ZRAM_CONFIG" ]] && PREV_ZRAM_CONFIG_EXISTED=1
[[ -f "$SWAPFILE" ]] && PREV_MANAGED_FILE_EXISTED=1
is_swap_active "$SWAPFILE" && PREV_MANAGED_ACTIVE=1
PREV_ACTIVE_SWAP="$(swapon --noheadings --raw --show=NAME,PRIO \
    2>/dev/null || true)"
PREV_SWAPPINESS="$(cat /proc/sys/vm/swappiness 2>/dev/null || true)"
PREV_CACHE_PRESSURE="$(cat /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true)"
PREV_OVERCOMMIT="$(cat /proc/sys/vm/overcommit_memory 2>/dev/null || true)"
PREV_OVERCOMMIT_RATIO="$(cat /proc/sys/vm/overcommit_ratio 2>/dev/null || true)"
PREV_WATERMARK="$(cat /proc/sys/vm/watermark_scale_factor 2>/dev/null || true)"

if command -v systemctl >/dev/null 2>&1 &&
   systemctl cat zramswap.service >/dev/null 2>&1; then
    systemctl is-active --quiet zramswap.service && PREV_ZRAM_ACTIVE=1
    systemctl is-enabled --quiet zramswap.service && PREV_ZRAM_ENABLED=1
fi

mkdir -p "$BACKUP_DIR"

backup_file "$FSTAB"
backup_file "$SYSCTL_FILE"
backup_file "$ZRAM_CONFIG"
# Deliberately NOT backing up the swapfile itself: copying gigabytes of
# swap contents is slow, fills the disk, and is useless for restoring.
# The old managed swapfile is kept in place / moved aside instead (see
# OLD_SWAP_BACKUP) until the new configuration is active.

info "Backups created in $BACKUP_DIR"

# -------------------- Rollback --------------------

restore_backup_file() {
    local target="$1"
    local existed="$2"
    local backup="$BACKUP_DIR/$(basename "$target")"

    if (( existed )) && [[ -f "$backup" ]]; then
        cp -a "$backup" "$target" || true
    elif (( ! existed )); then
        rm -f "$target" || true
    fi
}

# Best-effort restoration of the state recorded above. Every step is
# guarded so one failure does not stop the rest, and the caller preserves
# the original exit code.
do_rollback() {
    IN_ROLLBACK=1
    echo
    warn "Something failed. Attempting to roll back to the previous state..."
    warn "Backups are kept in $BACKUP_DIR"

    rm -f "$TMP_SWAPFILE" || true

    # Restore configuration files first.
    restore_backup_file "$FSTAB" "$PREV_FSTAB_EXISTED"
    restore_backup_file "$SYSCTL_FILE" "$PREV_SYSCTL_EXISTED"
    restore_backup_file "$ZRAM_CONFIG" "$PREV_ZRAM_CONFIG_EXISTED"

    # Restore live kernel values.
    [[ -n "$PREV_SWAPPINESS" ]] &&
        sysctl -qw "vm.swappiness=$PREV_SWAPPINESS" || true
    [[ -n "$PREV_CACHE_PRESSURE" ]] &&
        sysctl -qw "vm.vfs_cache_pressure=$PREV_CACHE_PRESSURE" || true
    [[ -n "$PREV_OVERCOMMIT" ]] &&
        sysctl -qw "vm.overcommit_memory=$PREV_OVERCOMMIT" || true
    [[ -n "$PREV_OVERCOMMIT_RATIO" ]] &&
        sysctl -qw "vm.overcommit_ratio=$PREV_OVERCOMMIT_RATIO" || true
    [[ -n "$PREV_WATERMARK" ]] &&
        sysctl -qw "vm.watermark_scale_factor=$PREV_WATERMARK" || true

    # Restore the managed swapfile.
    if [[ -f "$OLD_SWAP_BACKUP" ]]; then
        # The old file was moved aside; whatever is at $SWAPFILE now is
        # the new (failed) one.
        if is_swap_active "$SWAPFILE"; then
            swapoff "$SWAPFILE" || true
        fi
        rm -f "$SWAPFILE" || true
        mv "$OLD_SWAP_BACKUP" "$SWAPFILE" || true
        chmod 600 "$SWAPFILE" || true
        if (( PREV_MANAGED_ACTIVE )) && ! is_swap_active "$SWAPFILE"; then
            swapon -p 10 "$SWAPFILE" ||
                warn "Rollback could not re-enable $SWAPFILE."
        fi
    elif (( ! PREV_MANAGED_FILE_EXISTED )); then
        # There was no managed swapfile before; remove any new one.
        if is_swap_active "$SWAPFILE"; then
            swapoff "$SWAPFILE" || true
        fi
        rm -f "$SWAPFILE" || true
    else
        # Old file never moved; just re-enable it if it was active.
        if (( PREV_MANAGED_ACTIVE )) && ! is_swap_active "$SWAPFILE"; then
            swapon -p 10 "$SWAPFILE" ||
                warn "Rollback could not re-enable $SWAPFILE."
        fi
    fi

    # Restore the zramswap service to its previous state.
    if command -v systemctl >/dev/null 2>&1 &&
       [[ -d /run/systemd/system ]] &&
       systemctl cat zramswap.service >/dev/null 2>&1; then
        if (( PREV_ZRAM_ACTIVE )); then
            if (( PREV_ZRAM_ENABLED )); then
                systemctl enable zramswap.service >/dev/null 2>&1 || true
            fi
            systemctl restart zramswap.service ||
                warn "Rollback could not restart zramswap.service."
        elif systemctl is-active --quiet zramswap.service; then
            systemctl disable --now zramswap.service ||
                warn "Rollback could not stop zramswap.service."
        fi
    fi

    # Re-enable any other previously active swap areas that are now off
    # (mainly relevant when mode 4 failed part-way through). ZRAM devices
    # are handled through the service above.
    if [[ -n "$PREV_ACTIVE_SWAP" ]]; then
        local name prio
        while read -r name prio; do
            [[ -n "$name" ]] || continue
            [[ "$name" == "$SWAPFILE" ]] && continue
            case "$name" in /dev/zram*) continue ;; esac
            if ! is_swap_active "$name"; then
                if [[ "$prio" =~ ^[0-9]+$ ]]; then
                    swapon -p "$prio" "$name" ||
                        warn "Rollback could not re-enable $name."
                else
                    swapon "$name" ||
                        warn "Rollback could not re-enable $name."
                fi
            fi
        done <<< "$PREV_ACTIVE_SWAP"
    fi

    warn "Rollback attempt finished. Check the status below / with"
    warn "'swapon --show' and 'free -h' before retrying."
}

rollback_on_error() {
    local rc="$1"
    trap - ERR
    ROLLBACK_ARMED=0
    (( rc != 0 )) || rc=1
    do_rollback || true
    # Preserve the original failure instead of masking it.
    exit "$rc"
}

# Arm rollback only now: after confirmation and backup, before changes.
ROLLBACK_ARMED=1
trap 'rollback_on_error $?' ERR

# -------------------- Swapfile management --------------------

# Remove only the exact managed fstab line, never other lines that merely
# contain the marker or mention swap.

ensure_managed_fstab_entry() {
    if has_managed_fstab_entry; then
        return 0
    fi
    [[ -f "$FSTAB" ]] || touch "$FSTAB"
    # Make sure fstab ends with a newline before appending, so the new
    # entry does not get glued onto the previous line.
    if [[ -s "$FSTAB" ]] && [[ -n "$(tail -c 1 "$FSTAB")" ]]; then
        echo >> "$FSTAB"
    fi
    echo "$MANAGED_FSTAB_LINE" >> "$FSTAB"
}

# Disable and set aside the managed swapfile. The file is moved to
# OLD_SWAP_BACKUP, not deleted, until the whole run succeeds.
remove_managed_swap() {
    if is_swap_active "$SWAPFILE"; then
        check_swapoff_safety "$(swap_area_used_kb "$SWAPFILE")" "$SWAPFILE"
        swapoff "$SWAPFILE"
    fi

    remove_managed_fstab_entry

    if [[ -f "$SWAPFILE" ]]; then
        mv "$SWAPFILE" "$OLD_SWAP_BACKUP"
    fi
}

# Allocate the temporary swapfile with 600 permissions from the start.
# Returns 0 if the file is already formatted by btrfs mkswapfile.
build_temp_swapfile() {
    rm -f "$TMP_SWAPFILE"

    if [[ "$ROOT_FS_TYPE" == "btrfs" ]]; then
        # Preferred on btrfs: creates a NOCOW, uncompressed, formatted
        # swapfile in one step.
        if command -v btrfs >/dev/null 2>&1 &&
           { btrfs filesystem --help 2>&1 || true; } |
               grep -q mkswapfile; then
            info "Creating ${SWAP_MB} MB swapfile with btrfs mkswapfile..."
            if btrfs filesystem mkswapfile --size "${SWAP_MB}M" \
                   "$TMP_SWAPFILE"; then
                chmod 600 "$TMP_SWAPFILE"
                return 0
            fi
            warn "btrfs mkswapfile failed; falling back to NOCOW file."
            rm -f "$TMP_SWAPFILE"
        fi

        # Fallback: empty file, NOCOW (+C) before any data is written,
        # then allocate. Without NOCOW, swapon fails on btrfs.
        (umask 077; touch "$TMP_SWAPFILE")
        chmod 600 "$TMP_SWAPFILE"
        command -v chattr >/dev/null 2>&1 ||
            error "chattr not found; cannot create a NOCOW swapfile on btrfs."
        chattr +C "$TMP_SWAPFILE" ||
            error "Could not set NOCOW (chattr +C) on $TMP_SWAPFILE; swapfile creation on btrfs would fail."
    else
        (umask 077; touch "$TMP_SWAPFILE")
        chmod 600 "$TMP_SWAPFILE"
    fi

    info "Creating ${SWAP_MB} MB swapfile..."
    if command -v fallocate >/dev/null 2>&1 &&
       fallocate -l "${SWAP_MB}M" "$TMP_SWAPFILE"; then
        :
    else
        warn "fallocate unavailable or failed; writing with dd instead."
        # Truncate in place to keep permissions and btrfs NOCOW attribute.
        : > "$TMP_SWAPFILE"
        chmod 600 "$TMP_SWAPFILE"
        dd if=/dev/zero of="$TMP_SWAPFILE" \
            bs=1M count="$SWAP_MB" status=progress
    fi

    chmod 600 "$TMP_SWAPFILE"
    mkswap "$TMP_SWAPFILE"
}

create_managed_swap() {
    # Refuse to overwrite an unmanaged swapfile or fstab entry. The check
    # is for the exact managed line, not just the marker appearing
    # somewhere in fstab.
    if [[ -f "$SWAPFILE" ]] && ! has_managed_fstab_entry; then
        error "$SWAPFILE already exists and is not managed by this script."
    fi

    if [[ -f "$FSTAB" ]] &&
       awk -v managed="$MANAGED_FSTAB_LINE" \
           '$1 == "/swapfile" && $3 == "swap" && $0 != managed {found=1}
            END {exit !found}' "$FSTAB"; then
        error "An unmanaged /swapfile entry exists in /etc/fstab."
    fi

    # Idempotency: already active at the requested size with the correct
    # fstab line -> keep it, only fixing the live priority if needed.
    if managed_swap_already_correct; then
        if [[ "$(managed_swap_priority)" == "10" ]]; then
            info "Disk swap already active at ${SWAP_MB} MB; skipping recreation."
        else
            info "Disk swap already active at ${SWAP_MB} MB, but with the"
            info "wrong priority; re-enabling it with priority 10."
            check_swapoff_safety "$(swap_area_used_kb "$SWAPFILE")" \
                "$SWAPFILE"
            swapoff "$SWAPFILE"
            swapon -p 10 "$SWAPFILE"
        fi
        return 0
    fi

    # Build and format the new swapfile at a temporary path first. The old
    # managed swap stays active and untouched until this succeeds.
    build_temp_swapfile

    # Now swap the new file in, keeping the old file aside for rollback
    # until the whole run succeeds.
    if is_swap_active "$SWAPFILE"; then
        check_swapoff_safety "$(swap_area_used_kb "$SWAPFILE")" "$SWAPFILE"
        swapoff "$SWAPFILE"
    fi

    if [[ -f "$SWAPFILE" ]]; then
        mv "$SWAPFILE" "$OLD_SWAP_BACKUP"
    fi

    mv "$TMP_SWAPFILE" "$SWAPFILE"
    chmod 600 "$SWAPFILE"

    ensure_managed_fstab_entry

    # -p 10 so the priority applies immediately, not only after reboot.
    swapon -p 10 "$SWAPFILE"

    is_swap_active "$SWAPFILE" ||
        error "Disk swap did not become active."

    info "Disk swap enabled."
}

# -------------------- ZRAM management --------------------

configure_zram() {
    # zram-tools installation and algorithm validation already happened in
    # preflight_zram, before existing swap was touched.
    [[ -f "$ZRAM_CONFIG" ]] ||
        touch "$ZRAM_CONFIG"

    local desired_config
    desired_config="# Managed by VPS Memory Manager
ALGO=$ALGO
SIZE=$ZRAM_MB
PERCENT=$ZRAM_PERCENT
PRIORITY=100"
    if [[ -f "$ZRAM_CONFIG" ]] &&
       [[ "$(cat "$ZRAM_CONFIG")" == "$desired_config" ]] &&
       systemctl is-active --quiet zramswap.service &&
       swapon --noheadings --raw --show=NAME 2>/dev/null | grep -q '^/dev/zram'; then
        info "ZRAM already configured as requested; skipping restart."
        return 0
    fi
    printf '%s\n' "$desired_config" > "$ZRAM_CONFIG"

    systemctl enable zramswap.service
    systemctl restart zramswap.service

    systemctl is-active --quiet zramswap.service ||
        error "zramswap.service is not active after restart."
    swapon --noheadings --raw --show=NAME 2>/dev/null |
        grep -q '^/dev/zram' ||
        error "No ZRAM swap device became active after restarting zramswap."

    info "ZRAM service configured."
}


# -------------------- Apply selected mode --------------------

case "$MODE" in

    1)
        disable_zram_service
        create_managed_swap
        ;;

    2)
        # Install/validate ZRAM first; only then remove disk swap, so a
        # failure cannot leave the machine with no swap at all.
        preflight_zram
        remove_managed_swap
        configure_zram
        ;;

    3)
        preflight_zram
        create_managed_swap
        configure_zram
        ;;

    4)
        warn "This will disable all currently active swap areas."
        # Re-check safety right before acting; memory use may have
        # changed since the summary. Never a blind swapoff of everything.
        SWAP_USED_KB=$(( $(meminfo_kb SwapTotal) - $(meminfo_kb SwapFree) ))
        check_swapoff_safety "$SWAP_USED_KB" "all active swap"

        disable_zram_service

        # Swapoff the remaining listed active areas one by one.
        while read -r area; do
            [[ -n "$area" ]] || continue
            info "Disabling swap area: $area"
            swapoff "$area"
        done < <(swapon --noheadings --raw --show=NAME 2>/dev/null)

        # Removes only this script's managed fstab entry and file.
        remove_managed_swap

        warn_unmanaged_fstab_swap
        if [[ -f "$SYSCTL_FILE" ]]; then
            warn "$SYSCTL_FILE from a previous run was left untouched;"
            warn "its kernel settings still apply at boot. Remove it"
            warn "manually if you do not want that."
        fi
        ;;

esac

# -------------------- Apply sysctl settings --------------------
# Skipped entirely in mode 4.

if [[ "$MODE" != "4" ]]; then
    {
        echo "# Managed by VPS Memory Manager"
        echo "vm.swappiness=$SWAPPINESS"
        echo "vm.vfs_cache_pressure=$CACHE_PRESSURE"
        echo "vm.overcommit_memory=$OVERCOMMIT"
        echo "vm.watermark_scale_factor=$WATERMARK"
        # The ratio is only meaningful (and only written) for mode 2.
        if [[ "$OVERCOMMIT" == "2" ]]; then
            echo "vm.overcommit_ratio=$OVERCOMMIT_RATIO"
        fi
    } > "$SYSCTL_FILE"

    sysctl -p "$SYSCTL_FILE"
fi

# -------------------- Success: disarm rollback, clean up --------------------

trap - ERR
ROLLBACK_ARMED=0
rm -f "$TMP_SWAPFILE"
# The old managed swapfile was kept aside for rollback; it can go now.
rm -f "$OLD_SWAP_BACKUP"

# -------------------- Final status --------------------

echo
echo "=========================================="
echo "       CONFIGURATION COMPLETED"
echo "=========================================="

show_status

if [[ "$MODE" == "4" ]]; then
    warn_unmanaged_fstab_swap
fi

echo
echo "Backup directory:"
echo "$BACKUP_DIR"

echo
echo "Useful monitoring commands:"
echo "  free -h"
echo "  swapon --show"
echo "  zramctl"
echo "  vmstat 1"
echo "  journalctl -k -g 'Out of memory|Killed process'"

echo
echo "To inspect your configuration:"
[[ -f "$SYSCTL_FILE" ]] && echo "  cat $SYSCTL_FILE"
[[ -f "$ZRAM_CONFIG" ]] && echo "  cat $ZRAM_CONFIG"

echo
echo "Done."
