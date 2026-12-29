#!/usr/bin/env bash
# ==============================================================================
# btrfs-backup.sh — Incremental Btrfs Backup Manager (btrfs send | btrfs receive)
# Part of btrfs-backup-suite (https://github.com/nazagf/btrfs-backup-suite)
# License: MIT
# ==============================================================================
set -uo pipefail

readonly VERSION="1.0.0"
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

# ------------------------------------------------------------------------------
# Built-in Defaults (overridden by config.conf, environment variables, or CLI)
# ------------------------------------------------------------------------------
BACKUP_DEST=""
BACKUP_SUBDIR=""
DEST_COMPRESS="zstd:3"
LOCAL_SNAP_DIR="/.snapshots"
USE_COMPRESSED_SEND=1
MAX_EXTERNAL_KEEP=5

BACKUP_TARGETS=(
    "root:/"
    "home:/home:home"
)

CLEAN_TRASH="ask"
CONVERT_CACHE_SUBVOL="ask"
HOME_HOOK_USER=""

EFI_BACKUP_ENABLED=1
EFI_SRC="auto"
EFI_DEST_DIR="boot-efi"
WRITE_MANIFEST=1

# Runtime CLI state
CLI_CONFIG=""
CLI_DEST=""
DRY_RUN=0
ASSUME_YES=0
ACTION=""
declare -a CLI_TARGETS=()
declare -a ORIG_ARGS=()

# Runtime mount & cleanup state
LOADED_CONFIG="(built-in defaults)"
TARGET_USER=""
USER_HOME=""
TGT_PREFIX=""
TGT_MOUNT=""
TGT_HOOK=""
TGT_SNAP_DIR=""
declare -a FOUND_LOCAL_SNAPS=()
EXT_MNT=""
DEST_ROOT=""
ACTIVE_LOCAL_SNAP=""
ACTIVE_EXT_SNAP=""
SAVED_STTY=""
TTY_GUARD_ACTIVE=0

# Target user (for desktop media auto-detection and home hook)
resolve_target_user() {
    if [[ -n "${HOME_HOOK_USER:-}" ]]; then
        TARGET_USER="$HOME_HOOK_USER"
    else
        TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || id -nu 1000 2>/dev/null || id -un)}"
    fi
    USER_HOME=$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6 || true)
    USER_HOME="${USER_HOME:-/home/${TARGET_USER}}"
}

# ------------------------------------------------------------------------------
# Colors & Logging
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_GREEN='\033[1;32m'
    C_CYAN='\033[1;36m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[1;31m'
else
    C_RESET=''
    C_BOLD=''
    C_DIM=''
    C_GREEN=''
    C_CYAN=''
    C_YELLOW=''
    C_RED=''
fi

info()  { echo -e "${C_CYAN}[INFO]${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}[WARN]${C_RESET} $*"; }
err()   { echo -e "${C_RED}[ERROR]${C_RESET} $*" >&2; }

# ------------------------------------------------------------------------------
# Root Elevation & TTY Guard (prevents sudo use_pty + pv staircase corruption)
# ------------------------------------------------------------------------------
ensure_root() {
    if (( EUID != 0 )); then
        exec sudo --preserve-env=BTRFS_BACKUP_CONFIG,BTRFS_BACKUP_DEST -- "$0" "$@"
    fi
}

init_tty_guard() {
    if [[ -t 2 ]]; then
        SAVED_STTY=$(stty -g <&2 2>/dev/null || true)
        TTY_GUARD_ACTIVE=1
    fi
}

restore_tty() {
    if (( TTY_GUARD_ACTIVE )) && [[ -t 2 ]]; then
        if [[ -n "$SAVED_STTY" ]]; then
            stty "$SAVED_STTY" <&2 2>/dev/null || stty sane <&2 2>/dev/null || true
        else
            stty sane <&2 2>/dev/null || true
        fi
        printf '\r' >&2
    fi
}

cleanup_on_interrupt() {
    restore_tty
    echo ""
    warn "Interrupt received (Ctrl+C). Cleaning up incomplete snapshots..."
    if [[ -n "$ACTIVE_LOCAL_SNAP" ]] && [[ -d "$ACTIVE_LOCAL_SNAP" ]]; then
        btrfs subvolume delete "$ACTIVE_LOCAL_SNAP" >/dev/null 2>&1 || true
    fi
    if [[ -n "$ACTIVE_EXT_SNAP" ]] && [[ -d "$ACTIVE_EXT_SNAP" ]]; then
        btrfs subvolume delete "$ACTIVE_EXT_SNAP" >/dev/null 2>&1 || true
    fi
    exit 130
}

# ------------------------------------------------------------------------------
# Configuration Loading & Pure Validation Helpers
# ------------------------------------------------------------------------------
load_config() {
    local cfg_file=""

    if [[ -n "$CLI_CONFIG" ]]; then
        [[ -f "$CLI_CONFIG" ]] || { err "Configuration file not found: '${CLI_CONFIG}'"; return 1; }
        cfg_file="$CLI_CONFIG"
    elif [[ -n "${BTRFS_BACKUP_CONFIG:-}" ]]; then
        [[ -f "$BTRFS_BACKUP_CONFIG" ]] || { err "Configuration file in BTRFS_BACKUP_CONFIG not found: '${BTRFS_BACKUP_CONFIG}'"; return 1; }
        cfg_file="$BTRFS_BACKUP_CONFIG"
    elif [[ -f "${SCRIPT_DIR}/config.conf" ]]; then
        cfg_file="${SCRIPT_DIR}/config.conf"
    elif [[ -f "/etc/btrfs-backup-suite.conf" ]]; then
        cfg_file="/etc/btrfs-backup-suite.conf"
    fi

    if [[ -n "$cfg_file" ]]; then
        if ! bash -n "$cfg_file" 2>/dev/null; then
            err "Syntax error in configuration file: '${cfg_file}'"
            return 1
        fi
        # shellcheck disable=SC1090
        source "$cfg_file"
        LOADED_CONFIG="$cfg_file"
    else
        LOADED_CONFIG="(built-in defaults)"
    fi

    # Precedence: CLI --dest > env BTRFS_BACKUP_DEST > config BACKUP_DEST
    EXT_MNT="${BACKUP_DEST:-}"
    if [[ -n "${BTRFS_BACKUP_DEST:-}" ]]; then
        EXT_MNT="$BTRFS_BACKUP_DEST"
    fi
    if [[ -n "$CLI_DEST" ]]; then
        EXT_MNT="$CLI_DEST"
    fi

    # Sanitize BACKUP_SUBDIR (strip leading/trailing slashes and disallow '..')
    BACKUP_SUBDIR="${BACKUP_SUBDIR#/}"
    BACKUP_SUBDIR="${BACKUP_SUBDIR%/}"
    if [[ "$BACKUP_SUBDIR" == *".."* ]]; then
        err "Invalid BACKUP_SUBDIR (must not contain '..'): '${BACKUP_SUBDIR}'"
        return 1
    fi

    if ! [[ "$MAX_EXTERNAL_KEEP" =~ ^[0-9]+$ ]]; then
        err "MAX_EXTERNAL_KEEP must be a non-negative integer, got: '${MAX_EXTERNAL_KEEP}'"
        return 1
    fi

    return 0
}

# Parse a target spec: "prefix:mountpoint[:hook[:local_snap_dir]]"
# Populates global variables: TGT_PREFIX, TGT_MOUNT, TGT_HOOK, TGT_SNAP_DIR
parse_target_spec() {
    local spec="$1"
    local p="" m="" h="" s=""
    IFS=':' read -r p m h s <<< "$spec"

    if [[ -z "$p" ]] || ! [[ "$p" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        err "Invalid target prefix in '${spec}' (allowed: letters, digits, '.', '_', '-')."
        return 1
    fi
    if [[ -z "$m" || "$m" != /* ]]; then
        err "Invalid mountpoint in '${spec}' (must be an absolute path)."
        return 1
    fi
    h="${h:-none}"
    case "$h" in
        none|home|libvirt) ;;
        *)
            err "Unknown hook '${h}' in target '${spec}' (allowed: none, home, libvirt)."
            return 1
            ;;
    esac
    s="${s:-$LOCAL_SNAP_DIR}"
    if [[ "$s" != /* ]]; then
        err "Invalid local snapshot directory '${s}' in target '${spec}' (must be absolute)."
        return 1
    fi

    TGT_PREFIX="$p"
    TGT_MOUNT="$m"
    TGT_HOOK="$h"
    TGT_SNAP_DIR="$s"
    return 0
}

find_target_spec_by_prefix() {
    local wanted="$1"
    local spec
    for spec in "${BACKUP_TARGETS[@]}"; do
        parse_target_spec "$spec" || return 1
        if [[ "$TGT_PREFIX" == "$wanted" ]]; then
            return 0
        fi
    done
    err "Unknown target prefix: '${wanted}'. Configured targets: $(list_configured_prefixes)"
    return 1
}

list_configured_prefixes() {
    local -a names=()
    local spec p
    for spec in "${BACKUP_TARGETS[@]}"; do
        p="${spec%%:*}"
        names+=("$p")
    done
    echo "${names[*]}"
}

is_ro_subvolume() {
    local path="$1"
    [[ -d "$path" ]] || return 1
    [[ "$(stat -c %i "$path" 2>/dev/null || echo 0)" == "256" ]] || return 1
    btrfs property get -ts "$path" ro 2>/dev/null | grep -qx 'ro=true'
}

is_btrfs_subvolume() {
    local path="$1"
    [[ -d "$path" ]] || return 1
    [[ "$(stat -c %i "$path" 2>/dev/null || echo 0)" == "256" ]]
}

check_dependencies() {
    local missing=0
    local cmd
    for cmd in btrfs findmnt stat find sort; do
        if ! command -v "$cmd" &>/dev/null; then
            err "Required command not found: '${cmd}'"
            missing=1
        fi
    done
    (( missing == 0 ))
}

# ------------------------------------------------------------------------------
# 1. External Btrfs Destination Discovery & Preparation
# ------------------------------------------------------------------------------
detect_external_disk() {
    local root_uuid
    root_uuid=$(findmnt -rn -no UUID -T / 2>/dev/null || true)

    if [[ -z "$EXT_MNT" ]]; then
        local -a candidates=()
        local line target uuid
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            target=$(printf '%b' "$line")
            case "$target" in
                "/run/media/${TARGET_USER}/"*|"/media/${TARGET_USER}/"*|/run/media/*|/media/*|/mnt/*|/mnt)
                    uuid=$(findmnt -rn -no UUID -M "$target" 2>/dev/null || true)
                    if [[ -n "$root_uuid" && "$uuid" == "$root_uuid" ]]; then
                        continue
                    fi
                    candidates+=("$target")
                    ;;
            esac
        done < <(findmnt -rn -t btrfs -o TARGET 2>/dev/null || true)

        if (( ${#candidates[@]} == 1 )); then
            EXT_MNT="${candidates[0]}"
        elif (( ${#candidates[@]} > 1 )); then
            if (( ASSUME_YES == 1 )); then
                EXT_MNT="${candidates[0]}"
                warn "Multiple external Btrfs mounts detected; using first (--yes): '${EXT_MNT}'"
            else
                info "Multiple mounted external Btrfs filesystems detected:"
                local i
                for i in "${!candidates[@]}"; do
                    echo -e "  ${C_BOLD}$((i+1)))${C_RESET} ${candidates[$i]}"
                done
                local pick=""
                read -r -p "Select destination [1-${#candidates[@]}]: " pick
                if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#candidates[@]} )); then
                    EXT_MNT="${candidates[$((pick-1))]}"
                else
                    err "Invalid destination selection."
                    return 1
                fi
            fi
        fi
    fi

    if [[ -z "$EXT_MNT" ]] || [[ ! -d "$EXT_MNT" ]] || ! findmnt -rn -t btrfs "$EXT_MNT" &>/dev/null; then
        local dest_hint=""
        [[ -n "$EXT_MNT" ]] && dest_hint=" at: '${EXT_MNT}'"
        err "No mounted Btrfs backup destination found${dest_hint}."
        echo -e "  Connect and mount your external Btrfs drive, or specify it via:"
        echo -e "  ${C_BOLD}$(basename "$0") --dest /path/to/backup-drive${C_RESET}  (or set BACKUP_DEST in config.conf)"
        return 1
    fi

    # Resolve the mountpoint hosting EXT_MNT
    local dest_mnt_root
    dest_mnt_root=$(findmnt -rn -no TARGET -T "$EXT_MNT" 2>/dev/null || true)
    dest_mnt_root=$(printf '%b' "$dest_mnt_root")

    if [[ -n "$BACKUP_SUBDIR" ]]; then
        DEST_ROOT="${EXT_MNT%/}/${BACKUP_SUBDIR}"
    else
        DEST_ROOT="${EXT_MNT%/}"
    fi

    ok "External Btrfs destination: ${C_BOLD}${DEST_ROOT}${C_RESET}"

    if (( DRY_RUN == 0 )); then
        mkdir -p "$DEST_ROOT" || { err "Failed to create destination directory: '${DEST_ROOT}'"; return 1; }

        if [[ -n "$DEST_COMPRESS" ]] && [[ -n "$dest_mnt_root" ]]; then
            local cur_opts
            cur_opts=$(findmnt -rn -no OPTIONS -M "$dest_mnt_root" 2>/dev/null || true)
            if [[ "$cur_opts" != *"compress="* ]]; then
                info "Enabling mount compression (${DEST_COMPRESS}) on '${dest_mnt_root}'..."
                if ! mount -o "remount,compress=${DEST_COMPRESS}" "$dest_mnt_root"; then
                    warn "Could not remount '${dest_mnt_root}' with compress=${DEST_COMPRESS}; continuing with existing mount options."
                fi
            fi
        fi
    fi
    return 0
}

# ------------------------------------------------------------------------------
# 2. Target Hooks (home: Trash + ~/.cache subvolume | libvirt: XML/NVRAM/swtpm)
# ------------------------------------------------------------------------------
prepare_home_cache_and_trash() {
    local cache_dir="${USER_HOME}/.cache"
    local trash_dir="${USER_HOME}/.local/share/Trash"

    # A. Trash cleanup
    if [[ -d "${trash_dir}/files" ]] && [[ "$CLEAN_TRASH" != "never" ]]; then
        local trash_size
        trash_size=$(du -sh "$trash_dir" 2>/dev/null | awk '{print $1}' || echo "0B")
        local do_clean=0
        if [[ "$CLEAN_TRASH" == "always" ]]; then
            do_clean=1
        elif [[ "$CLEAN_TRASH" == "ask" ]]; then
            if (( ASSUME_YES == 1 )); then
                do_clean=0
                info "Skipping Trash cleanup in non-interactive mode (set CLEAN_TRASH=\"always\" to enable)."
            else
                local ans=""
                read -r -p "Empty Trash for '${TARGET_USER}' (${trash_size}) before snapshotting? [y/N]: " ans
                [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]] && do_clean=1
            fi
        fi

        if (( do_clean == 1 )); then
            if (( DRY_RUN == 1 )); then
                info "[DRY-RUN] Would empty Trash (${trash_size}) at '${trash_dir}'."
            else
                info "Emptying Trash (${trash_size})..."
                rm -rf "${trash_dir}/files/"* "${trash_dir}/files/".[!.]* "${trash_dir}/files/"..?* \
                       "${trash_dir}/info/"* 2>/dev/null || true
                ok "Trash emptied."
            fi
        fi
    fi

    # B. ~/.cache nested Btrfs subvolume exclusion (inode 256)
    [[ "$CONVERT_CACHE_SUBVOL" == "never" ]] && return 0

    local home_fs
    home_fs=$(findmnt -rn -no FSTYPE -T "$USER_HOME" 2>/dev/null || true)
    if [[ "$home_fs" != "btrfs" ]]; then
        warn "'${USER_HOME}' is not on Btrfs (${home_fs:-unknown}); skipping ~/.cache subvolume check."
        return 0
    fi

    if [[ -d "$cache_dir" ]]; then
        if is_btrfs_subvolume "$cache_dir"; then
            ok "'${cache_dir}' is already a Btrfs subvolume (automatically excluded from snapshots)."
            return 0
        fi

        local cache_size
        cache_size=$(du -sh "$cache_dir" 2>/dev/null | awk '{print $1}' || echo "?")
        local do_convert=0
        if [[ "$CONVERT_CACHE_SUBVOL" == "always" ]]; then
            do_convert=1
        elif [[ "$CONVERT_CACHE_SUBVOL" == "ask" ]]; then
            if (( ASSUME_YES == 1 )); then
                info "Keeping '${cache_dir}' as a regular directory in non-interactive mode (set CONVERT_CACHE_SUBVOL=\"always\" to auto-convert)."
            else
                warn "'${cache_dir}' is a regular directory (${cache_size}) and will be included in snapshots."
                local resp=""
                read -r -p "Clear its contents and convert it into a nested Btrfs subvolume to exclude it? [y/N]: " resp
                [[ "${resp,,}" == "y" || "${resp,,}" == "yes" ]] && do_convert=1
            fi
        fi

        if (( do_convert == 1 )); then
            if (( DRY_RUN == 1 )); then
                info "[DRY-RUN] Would convert '${cache_dir}' (${cache_size}) into a nested Btrfs subvolume."
            else
                info "Clearing '${cache_dir}' (${cache_size}) and creating nested Btrfs subvolume..."
                rm -rf "$cache_dir"
                btrfs subvolume create "$cache_dir" >/dev/null
                chown "$(id -u "$TARGET_USER"):$(id -g "$TARGET_USER")" "$cache_dir"
                chmod 0700 "$cache_dir"
                ok "'${cache_dir}' converted into a Btrfs subvolume (inode $(stat -c %i "$cache_dir"))."
            fi
        fi
    else
        if (( DRY_RUN == 1 )); then
            info "[DRY-RUN] Would create nested Btrfs subvolume '${cache_dir}'."
        else
            btrfs subvolume create "$cache_dir" >/dev/null
            chown "$(id -u "$TARGET_USER"):$(id -g "$TARGET_USER")" "$cache_dir"
            chmod 0700 "$cache_dir"
            ok "Created nested Btrfs subvolume '${cache_dir}'."
        fi
    fi
}

prepare_libvirt_aux() {
    local mountpoint="$1"
    local aux_dir="${mountpoint%/}/.aux_metadata"
    if (( DRY_RUN == 1 )); then
        info "[DRY-RUN] Would copy libvirt XMLs, UEFI NVRAM, and swtpm state into '${aux_dir}'."
        return 0
    fi
    info "Exporting libvirt XML definitions, UEFI NVRAM, and swtpm state to '${aux_dir}'..."
    mkdir -p "${aux_dir}/qemu" "${aux_dir}/nvram"
    cp -a /etc/libvirt/qemu/*.xml "${aux_dir}/qemu/" 2>/dev/null || true
    cp -a /var/lib/libvirt/qemu/nvram/* "${aux_dir}/nvram/" 2>/dev/null || true
    if [[ -d /var/lib/libvirt/swtpm ]]; then
        cp -a /var/lib/libvirt/swtpm "${aux_dir}/" 2>/dev/null || true
    fi
    ok "Libvirt metadata synced to '${aux_dir}'."
}

# ------------------------------------------------------------------------------
# 3. Backup Manifest Writer (non-sensitive layout hints for btrfs-restore.sh)
# ------------------------------------------------------------------------------
detect_efi_mount() {
    if [[ "$EFI_SRC" != "auto" ]]; then
        echo "$EFI_SRC"
        return 0
    fi
    local cand fstype
    for cand in /boot/efi /efi /boot; do
        if [[ -d "$cand" ]] && findmnt -rn -M "$cand" &>/dev/null; then
            fstype=$(findmnt -rn -no FSTYPE -M "$cand" 2>/dev/null || true)
            if [[ "$fstype" == "vfat" || "$fstype" == "fat32" ]]; then
                echo "$cand"
                return 0
            fi
        fi
    done
    echo ""
}

detect_bootloader_hint() {
    local efi_mnt="$1"
    if [[ -f /etc/kernel/cmdline ]] && [[ -d /etc/mkinitcpio.d ]]; then
        if [[ -n "$efi_mnt" && -d "${efi_mnt}/EFI/Linux" ]] && compgen -G "${efi_mnt}/EFI/Linux/*.efi" >/dev/null; then
            echo "uki"
            return 0
        fi
    fi
    if [[ -n "$efi_mnt" && -d "${efi_mnt}/loader/entries" ]]; then
        echo "systemd-boot"
        return 0
    fi
    if [[ -f /etc/default/grub ]] || [[ -d /boot/grub ]] || [[ -d /boot/grub2 ]]; then
        echo "grub"
        return 0
    fi
    echo "unknown"
}

extract_mount_subvol() {
    local mnt="$1"
    local opts sv=""
    opts=$(findmnt -rn -no OPTIONS -M "$mnt" 2>/dev/null || true)
    if [[ "$opts" =~ subvol=([^,]+) ]]; then
        sv="${BASH_REMATCH[1]}"
        sv="${sv#/}"
    fi
    echo "$sv"
}

write_backup_manifest() {
    (( WRITE_MANIFEST == 1 )) || return 0
    (( DRY_RUN == 0 )) || return 0
    [[ -n "$DEST_ROOT" && -d "$DEST_ROOT" ]] || return 0

    local root_uuid root_sv home_sv efi_mnt bl_hint manifest_file
    root_uuid=$(findmnt -rn -no UUID -M / 2>/dev/null || true)
    root_sv=$(extract_mount_subvol "/")
    home_sv=""
    if findmnt -rn -M /home &>/dev/null; then
        local home_uuid
        home_uuid=$(findmnt -rn -no UUID -M /home 2>/dev/null || true)
        if [[ "$home_uuid" == "$root_uuid" ]]; then
            home_sv=$(extract_mount_subvol "/home")
        fi
    fi
    efi_mnt=$(detect_efi_mount)
    bl_hint=$(detect_bootloader_hint "$efi_mnt")
    manifest_file="${DEST_ROOT}/backup-manifest.conf"

    cat > "$manifest_file" <<EOF
# Auto-generated by btrfs-backup.sh v${VERSION} (non-sensitive layout metadata)
MANIFEST_GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
MANIFEST_BTRFS_UUID="${root_uuid}"
MANIFEST_ROOT_SUBVOL="${root_sv}"
MANIFEST_HOME_SUBVOL="${home_sv}"
MANIFEST_EFI_MOUNT="${efi_mnt}"
MANIFEST_BOOTLOADER_HINT="${bl_hint}"
EOF
    ok "Layout manifest updated: ${C_BOLD}${manifest_file}${C_RESET}"
}

# ------------------------------------------------------------------------------
# 4. Core Incremental / Full Send-Receive Engine
# ------------------------------------------------------------------------------
backup_target_spec() {
    local spec="$1"
    parse_target_spec "$spec" || return 1

    local prefix="$TGT_PREFIX"
    local source_mnt="$TGT_MOUNT"
    local hook="$TGT_HOOK"
    local snap_dir="$TGT_SNAP_DIR"

    echo -e "\n${C_BOLD}============================================================${C_RESET}"
    echo -e "${C_BOLD}▶ Starting backup: ${source_mnt} (prefix: ${prefix}_*)${C_RESET}"
    echo -e "${C_BOLD}============================================================${C_RESET}"

    if [[ ! -d "$source_mnt" ]]; then
        err "Source path does not exist: '${source_mnt}'"
        return 1
    fi

    local src_fstype src_uuid
    src_fstype=$(findmnt -rn -no FSTYPE -T "$source_mnt" 2>/dev/null || true)
    if [[ "$src_fstype" != "btrfs" ]]; then
        err "Source '${source_mnt}' is not on Btrfs (detected: ${src_fstype:-none})."
        return 1
    fi
    if ! is_btrfs_subvolume "$source_mnt"; then
        err "Source '${source_mnt}' is a regular directory, not a Btrfs subvolume root (inode 256)."
        return 1
    fi
    src_uuid=$(findmnt -rn -no UUID -T "$source_mnt" 2>/dev/null || true)

    if [[ ! -d "$snap_dir" ]]; then
        if (( DRY_RUN == 1 )); then
            info "[DRY-RUN] Local snapshot directory '${snap_dir}' does not exist yet and would be created as a Btrfs subvolume."
        else
            mkdir -p "$(dirname "$snap_dir")"
            if ! btrfs subvolume create "$snap_dir" >/dev/null 2>&1; then
                mkdir -p "$snap_dir" || { err "Failed to create local snapshot directory: '${snap_dir}'"; return 1; }
            fi
            chmod 0750 "$snap_dir"
            ok "Created local snapshot directory: ${snap_dir}"
        fi
    fi

    if [[ -d "$snap_dir" ]]; then
        local snap_uuid
        snap_uuid=$(findmnt -rn -no UUID -T "$snap_dir" 2>/dev/null || true)
        if [[ -n "$src_uuid" && -n "$snap_uuid" && "$src_uuid" != "$snap_uuid" ]]; then
            err "Local snapshot directory '${snap_dir}' is on a different Btrfs filesystem than '${source_mnt}'."
            err "Specify a local snapshot directory on the same Btrfs filesystem as the 4th field in BACKUP_TARGETS."
            return 1
        fi
    fi

    detect_external_disk || return 1

    # Prevent sending to the exact same Btrfs filesystem UUID
    local dst_uuid
    dst_uuid=$(findmnt -rn -no UUID -T "$EXT_MNT" 2>/dev/null || true)
    if [[ -n "$src_uuid" && -n "$dst_uuid" && "$src_uuid" == "$dst_uuid" ]]; then
        err "Safety check failed: source '${source_mnt}' and destination '${DEST_ROOT}' share the same Btrfs UUID (${src_uuid})."
        return 1
    fi

    # Execute pre-snapshot hook
    case "$hook" in
        home)    prepare_home_cache_and_trash ;;
        libvirt) prepare_libvirt_aux "$source_mnt" ;;
        none)    ;;
    esac

    # Build collision-free snapshot name
    local new_name
    new_name="${prefix}_$(date +%F)"
    if [[ -e "${snap_dir}/${new_name}" || -e "${DEST_ROOT}/${new_name}" ]]; then
        new_name="${prefix}_$(date +%F_%H%M)"
    fi
    if [[ -e "${snap_dir}/${new_name}" || -e "${DEST_ROOT}/${new_name}" ]]; then
        new_name="${prefix}_$(date +%F_%H%M%S)"
    fi
    local new_local_snap="${snap_dir}/${new_name}"

    # Find latest valid read-only common parent snapshot present on BOTH local and external disks
    local parent_snap=""
    local parent_name=""
    local -a old_local_snaps=()
    local snap_path sname

    if [[ -d "$snap_dir" ]]; then
        while IFS= read -r snap_path; do
            [[ -z "$snap_path" ]] && continue
            is_btrfs_subvolume "$snap_path" || continue
            sname=$(basename "$snap_path")
            old_local_snaps+=("$snap_path")
            if is_ro_subvolume "$snap_path" && is_ro_subvolume "${DEST_ROOT}/${sname}"; then
                parent_snap="$snap_path"
                parent_name="$sname"
            fi
        done < <(find "$snap_dir" -maxdepth 1 -mindepth 1 -type d -name "${prefix}_*" 2>/dev/null | sort)
    fi

    local -a send_opts=()
    if (( USE_COMPRESSED_SEND == 1 )) && btrfs send --help 2>&1 | grep -q -- '--compressed-data'; then
        send_opts+=(--compressed-data)
    fi

    if (( DRY_RUN == 1 )); then
        info "[DRY-RUN] Source:      ${source_mnt}"
        info "[DRY-RUN] Snapshot:    ${new_local_snap} -> ${DEST_ROOT}/${new_name}"
        if [[ -n "$parent_snap" ]]; then
            ok "[DRY-RUN] Mode:        INCREMENTAL (parent: ${parent_name})"
        else
            warn "[DRY-RUN] Mode:        FULL (no common read-only parent snapshot found)"
        fi
        info "[DRY-RUN] Send flags:  ${send_opts[*]:-(none)}"
        info "[DRY-RUN] Local rotation would remove ${#old_local_snaps[@]} old anchor(s)."
        return 0
    fi

    # 1. Create read-only local snapshot (non-recursive: nested subvolumes are excluded)
    info "Creating read-only snapshot: ${C_BOLD}${new_local_snap}${C_RESET}..."
    if ! btrfs subvolume snapshot -r "$source_mnt" "$new_local_snap" >/dev/null; then
        err "Failed to create read-only snapshot '${new_local_snap}'."
        return 1
    fi
    ACTIVE_LOCAL_SNAP="$new_local_snap"
    ACTIVE_EXT_SNAP="${DEST_ROOT}/${new_name}"

    # 2. Send stream (incremental if common parent found, otherwise full)
    local send_status=0
    if [[ -n "$parent_snap" ]]; then
        ok "Common parent found on both disks: ${C_BOLD}${parent_name}${C_RESET}"
        info "Sending INCREMENTAL stream (-p ${parent_name} -> ${new_name})..."
        if command -v pv &>/dev/null && [[ -t 2 ]]; then
            btrfs send "${send_opts[@]}" -p "$parent_snap" "$new_local_snap" \
                | pv -trb \
                | btrfs receive "$DEST_ROOT/" || send_status=$?
            restore_tty
        else
            btrfs send "${send_opts[@]}" -p "$parent_snap" "$new_local_snap" \
                | btrfs receive "$DEST_ROOT/" || send_status=$?
        fi
    else
        warn "No common read-only parent snapshot found for '${prefix}_*'."
        info "Sending FULL stream of ${new_name} (this subvolume only; nested subvolumes excluded)..."
        if command -v pv &>/dev/null && [[ -t 2 ]]; then
            btrfs send "${send_opts[@]}" "$new_local_snap" \
                | pv -trb \
                | btrfs receive "$DEST_ROOT/" || send_status=$?
            restore_tty
        else
            btrfs send "${send_opts[@]}" "$new_local_snap" \
                | btrfs receive "$DEST_ROOT/" || send_status=$?
        fi
    fi

    if (( send_status != 0 )); then
        err "Transfer failed (exit code ${send_status}). Preserving previous parent and cleaning up incomplete snapshots."
        btrfs subvolume delete "$new_local_snap" >/dev/null 2>&1 || true
        if [[ -d "${DEST_ROOT}/${new_name}" ]]; then
            btrfs subvolume delete "${DEST_ROOT}/${new_name}" >/dev/null 2>&1 || true
        fi
        ACTIVE_LOCAL_SNAP=""
        ACTIVE_EXT_SNAP=""
        return 1
    fi

    ACTIVE_LOCAL_SNAP=""
    ACTIVE_EXT_SNAP=""
    ok "Transfer complete: ${C_BOLD}${DEST_ROOT}/${new_name}${C_RESET}"

    # 3. Rotate old local anchor snapshots (retain only the newly confirmed snapshot as next parent)
    local old_s
    for old_s in "${old_local_snaps[@]}"; do
        if [[ "$old_s" != "$new_local_snap" ]]; then
            info "Rotating old local anchor snapshot: ${old_s}..."
            btrfs subvolume delete "$old_s" >/dev/null
        fi
    done

    # 4. External retention policy (keep latest $MAX_EXTERNAL_KEEP snapshots per prefix)
    if (( MAX_EXTERNAL_KEEP > 0 )); then
        local -a ext_snaps=()
        local esnap
        while IFS= read -r esnap; do
            [[ -z "$esnap" ]] && continue
            is_btrfs_subvolume "$esnap" || continue
            ext_snaps+=("$esnap")
        done < <(find "$DEST_ROOT" -maxdepth 1 -mindepth 1 -type d -name "${prefix}_*" 2>/dev/null | sort)

        local total_ext=${#ext_snaps[@]}
        if (( total_ext > MAX_EXTERNAL_KEEP )); then
            local to_delete=$(( total_ext - MAX_EXTERNAL_KEEP ))
            info "Applying external retention policy (keeping last ${MAX_EXTERNAL_KEEP} of ${total_ext})..."
            local i
            for (( i=0; i<to_delete; i++ )); do
                if [[ "${ext_snaps[$i]}" != "${DEST_ROOT}/${new_name}" ]]; then
                    info "Pruning old external snapshot: ${ext_snaps[$i]}"
                    btrfs subvolume delete "${ext_snaps[$i]}" >/dev/null
                fi
            done
        fi
    fi

    info "Flushing filesystem buffers (sync)..."
    sync
    ok "Backup of ${source_mnt} finished! Active local anchor: ${new_local_snap}"
    return 0
}

# ------------------------------------------------------------------------------
# 5. EFI System Partition Backup (rsync)
# ------------------------------------------------------------------------------
backup_efi() {
    echo -e "\n${C_BOLD}============================================================${C_RESET}"
    echo -e "${C_BOLD}▶ Starting EFI System Partition backup (rsync)${C_RESET}"
    echo -e "${C_BOLD}============================================================${C_RESET}"

    if ! command -v rsync &>/dev/null; then
        err "Required command 'rsync' not found. Please install rsync using your distribution's package manager."
        return 1
    fi

    local resolved_efi
    resolved_efi=$(detect_efi_mount)
    if [[ -z "$resolved_efi" || ! -d "$resolved_efi" ]] || ! findmnt -rn "$resolved_efi" &>/dev/null; then
        err "No mounted EFI System Partition found (EFI_SRC='${EFI_SRC}')."
        return 1
    fi

    detect_external_disk || return 1

    local efi_dest="${DEST_ROOT}/${EFI_DEST_DIR}"
    if (( DRY_RUN == 1 )); then
        info "[DRY-RUN] Would rsync '${resolved_efi}/' -> '${efi_dest}/' (--delete)."
        return 0
    fi

    mkdir -p "$efi_dest"
    info "Syncing ${resolved_efi}/ -> ${efi_dest}/ (--delete)..."

    local -a rsync_opts=(-a --delete)
    if rsync --help 2>&1 | grep -q -- '--info'; then
        rsync_opts+=(--info=progress2)
    fi

    local rsync_status=0
    rsync "${rsync_opts[@]}" "${resolved_efi}/" "${efi_dest}/" || rsync_status=$?
    restore_tty

    if (( rsync_status != 0 )); then
        err "rsync of '${resolved_efi}' failed (exit code ${rsync_status})."
        return 1
    fi

    info "Flushing filesystem buffers (sync)..."
    sync
    ok "EFI backup finished: ${C_BOLD}${efi_dest}${C_RESET}"
    return 0
}

# ------------------------------------------------------------------------------
# 6. Snapshot Listing & Local Exclusive Space Inspector
# ------------------------------------------------------------------------------
collect_local_anchor_snapshots() {
    FOUND_LOCAL_SNAPS=()
    local -A seen_paths=()
    local spec snap_path
    for spec in "${BACKUP_TARGETS[@]}"; do
        parse_target_spec "$spec" || continue
        [[ -d "$TGT_SNAP_DIR" ]] || continue
        while IFS= read -r snap_path; do
            [[ -z "$snap_path" ]] && continue
            is_btrfs_subvolume "$snap_path" || continue
            if [[ -z "${seen_paths[$snap_path]:-}" ]]; then
                seen_paths["$snap_path"]=1
                FOUND_LOCAL_SNAPS+=("$snap_path")
            fi
        done < <(find "$TGT_SNAP_DIR" -maxdepth 1 -mindepth 1 -type d -name "${TGT_PREFIX}_*" 2>/dev/null | sort)
    done
}

list_snapshots() {
    echo -e "\n${C_BOLD}=== Snapshot Inventory ===${C_RESET}"
    info "Config file: ${LOADED_CONFIG}"

    echo -e "\n${C_BOLD}Local anchor snapshots:${C_RESET}"
    collect_local_anchor_snapshots
    if (( ${#FOUND_LOCAL_SNAPS[@]} == 0 )); then
        echo "  (none)"
    else
        local s
        for s in "${FOUND_LOCAL_SNAPS[@]}"; do
            local ro_tag="rw"
            is_ro_subvolume "$s" && ro_tag="ro"
            echo -e "  • ${s} ${C_DIM}[${ro_tag}]${C_RESET}"
        done
    fi

    echo -e "\n${C_BOLD}External destination snapshots:${C_RESET}"
    if detect_external_disk; then
        local spec
        for spec in "${BACKUP_TARGETS[@]}"; do
            parse_target_spec "$spec" || continue
            local -a ext_list=()
            local p
            while IFS= read -r p; do
                [[ -z "$p" ]] && continue
                is_btrfs_subvolume "$p" || continue
                ext_list+=("$(basename "$p")")
            done < <(find "$DEST_ROOT" -maxdepth 1 -mindepth 1 -type d -name "${TGT_PREFIX}_*" 2>/dev/null | sort)
            if (( ${#ext_list[@]} > 0 )); then
                echo -e "  ${C_GREEN}${TGT_PREFIX}_*${C_RESET} (${#ext_list[@]}): ${ext_list[*]}  ${C_DIM}[latest: ${ext_list[-1]}]${C_RESET}"
            else
                echo -e "  ${C_YELLOW}${TGT_PREFIX}_*${C_RESET}: (none)"
            fi
        done
        if [[ -d "${DEST_ROOT}/${EFI_DEST_DIR}" ]]; then
            ok "EFI backup directory present: '${DEST_ROOT}/${EFI_DEST_DIR}'"
        fi
    fi
}

free_local_space() {
    echo -e "\n${C_BOLD}=== Local Anchor Snapshots & Exclusive Space ===${C_RESET}"
    collect_local_anchor_snapshots

    if (( ${#FOUND_LOCAL_SNAPS[@]} == 0 )); then
        ok "No local backup anchor snapshots found."
        return 0
    fi

    echo -e "Calculating exclusive space retained by local anchor snapshots...\n"
    btrfs filesystem du -s "${FOUND_LOCAL_SNAPS[@]}"
    echo ""
    warn "The 'Exclusive' column shows how much disk space would be reclaimed immediately by deleting each snapshot."
    warn "Deleting a local anchor before running the next incremental backup will force the next backup to be Full."
    echo ""

    (( DRY_RUN == 1 )) && return 0

    local confirm=""
    read -r -p "Delete any of these local anchor snapshots now? [y/N]: " confirm
    if [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]]; then
        local i
        for i in "${!FOUND_LOCAL_SNAPS[@]}"; do
            echo -e "  ${C_BOLD}$((i+1)))${C_RESET} ${FOUND_LOCAL_SNAPS[$i]}"
        done
        echo -e "  ${C_BOLD}A)${C_RESET} Delete all"
        echo -e "  ${C_BOLD}0)${C_RESET} Cancel"
        local choice=""
        read -r -p "Choose option: " choice
        if [[ "${choice,,}" == "a" ]]; then
            local s
            for s in "${FOUND_LOCAL_SNAPS[@]}"; do
                btrfs subvolume delete "$s" >/dev/null
            done
            ok "All local anchor snapshots deleted."
        elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#FOUND_LOCAL_SNAPS[@]} )); then
            local target="${FOUND_LOCAL_SNAPS[$((choice-1))]}"
            btrfs subvolume delete "$target" >/dev/null
            ok "Deleted snapshot: ${target}"
        else
            info "Operation cancelled."
        fi
    fi
}

# ------------------------------------------------------------------------------
# 7. Interactive Menu & CLI Argument Parser
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
btrfs-backup.sh v${VERSION} — Incremental Btrfs Backup Manager (send | receive)

Usage:
  $(basename "$0") [OPTIONS] [ACTION]

Options:
  -c, --config <file>     Load configuration from <file>
  -d, --dest <dir>        Override external Btrfs destination mountpoint
  -n, --dry-run           Show planned snapshots/mode without making changes
  -y, --yes               Non-interactive mode (suitable for cron/systemd timers)
  -v, --version           Print version and exit
  -h, --help              Show this help message and exit

Actions (omit to open the interactive menu):
  -t, --target <prefix>   Back up a configured target prefix (may be repeated)
  --all                   Back up all configured targets (plus EFI if enabled)
  --efi                   Back up the EFI System Partition only (via rsync)
  --list                  List local anchor snapshots and external snapshots
  --free-space            Inspect exclusive space retained by local anchors
  --prep-home             Convert ~/.cache to a nested Btrfs subvolume / empty Trash

Environment Variables:
  BTRFS_BACKUP_CONFIG     Path to configuration file
  BTRFS_BACKUP_DEST       External Btrfs destination mountpoint

Examples:
  $(basename "$0")                                # Interactive menu
  $(basename "$0") --all                          # Back up all targets + EFI
  $(basename "$0") --target root --target home    # Back up selected targets
  $(basename "$0") --dry-run --all                # Preview incremental vs. full plan
  $(basename "$0") -c /etc/btrfs-backup.conf -y --all
EOF
}

run_all_backups() {
    local failures=0
    local spec
    for spec in "${BACKUP_TARGETS[@]}"; do
        if ! backup_target_spec "$spec"; then
            failures=$((failures + 1))
        fi
    done

    if (( EFI_BACKUP_ENABLED == 1 )); then
        if ! backup_efi; then
            failures=$((failures + 1))
        fi
    fi

    write_backup_manifest

    if (( failures > 0 )); then
        err "Completed with ${failures} failed backup step(s)."
        return 1
    fi
    return 0
}

show_menu() {
    local dest_display="${EXT_MNT:-<auto-detect>}"
    [[ -n "$BACKUP_SUBDIR" && -n "$EXT_MNT" ]] && dest_display="${EXT_MNT%/}/${BACKUP_SUBDIR}"

    echo -e "\n${C_BOLD}╔══════════════════════════════════════════════════════════════╗${C_RESET}"
    echo -e "${C_BOLD}║           Btrfs Incremental Backup Manager v${VERSION}            ║${C_RESET}"
    echo -e "${C_BOLD}╚══════════════════════════════════════════════════════════════╝${C_RESET}"
    echo -e "  Config      : ${C_CYAN}${LOADED_CONFIG}${C_RESET}"
    echo -e "  Destination : ${C_CYAN}${dest_display}${C_RESET}"
    if (( MAX_EXTERNAL_KEEP > 0 )); then
        echo -e "  Retention   : ${C_CYAN}Last ${MAX_EXTERNAL_KEEP} snapshots per target${C_RESET}\n"
    else
        echo -e "  Retention   : ${C_CYAN}Unlimited (pruning disabled)${C_RESET}\n"
    fi

    local idx=1
    local spec
    local -a menu_specs=()
    for spec in "${BACKUP_TARGETS[@]}"; do
        parse_target_spec "$spec" || continue
        menu_specs+=("$spec")
        local hook_note=""
        [[ "$TGT_HOOK" != "none" ]] && hook_note=" ${C_DIM}[hook: ${TGT_HOOK}]${C_RESET}"
        printf '  %b%2d)%b Back up %b%-12s%b (%s)%b\n' "$C_BOLD" "$idx" "$C_RESET" "$C_GREEN" "$TGT_PREFIX" "$C_RESET" "$TGT_MOUNT" "$hook_note"
        idx=$((idx + 1))
    done

    local opt_efi=0
    if (( EFI_BACKUP_ENABLED == 1 )); then
        opt_efi=$idx
        printf '  %b%2d)%b Back up %b%-12s%b (ESP via rsync)\n' "$C_BOLD" "$opt_efi" "$C_RESET" "$C_GREEN" "EFI" "$C_RESET"
        idx=$((idx + 1))
    fi

    local opt_all=$idx;   idx=$((idx + 1))
    local opt_list=$idx;  idx=$((idx + 1))
    local opt_space=$idx; idx=$((idx + 1))
    local opt_prep=$idx

    local all_suffix=""
    (( EFI_BACKUP_ENABLED == 1 )) && all_suffix=" + EFI"
    printf '  %b%2d)%b Back up %b%-12s%b (all targets%s)\n' "$C_BOLD" "$opt_all" "$C_RESET" "$C_GREEN" "ALL" "$C_RESET" "$all_suffix"
    printf '  %b%2d)%b List local & external snapshots\n' "$C_BOLD" "$opt_list" "$C_RESET"
    printf '  %b%2d)%b %bInspect / free local anchor space%b (--free-space)\n' "$C_BOLD" "$opt_space" "$C_RESET" "$C_YELLOW" "$C_RESET"
    printf '  %b%2d)%b Prepare %b~/.cache%b subvolume & Trash now\n' "$C_BOLD" "$opt_prep" "$C_RESET" "$C_CYAN" "$C_RESET"
    printf '  %b 0)%b Exit\n\n' "$C_BOLD" "$C_RESET"

    local opt=""
    read -r -p "Select an option [0-${opt_prep}]: " opt
    case "$opt" in
        0|q|Q|"") info "Exiting."; exit 0 ;;
    esac

    if ! [[ "$opt" =~ ^[0-9]+$ ]]; then
        err "Invalid option: '${opt}'"
        exit 1
    fi

    if (( opt >= 1 && opt <= ${#menu_specs[@]} )); then
        backup_target_spec "${menu_specs[$((opt-1))]}"
        write_backup_manifest
    elif (( opt_efi > 0 && opt == opt_efi )); then
        backup_efi
    elif (( opt == opt_all )); then
        run_all_backups
    elif (( opt == opt_list )); then
        list_snapshots
    elif (( opt == opt_space )); then
        free_local_space
    elif (( opt == opt_prep )); then
        prepare_home_cache_and_trash
    else
        err "Invalid option: '${opt}'"
        exit 1
    fi
}

parse_cli_args() {
    ORIG_ARGS=("$@")
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -v|--version)
                echo "btrfs-backup.sh ${VERSION}"
                exit 0
                ;;
            -c|--config)
                [[ $# -ge 2 ]] || { err "Option '$1' requires a file path."; exit 1; }
                CLI_CONFIG="$2"
                shift 2
                ;;
            -d|--dest)
                [[ $# -ge 2 ]] || { err "Option '$1' requires a directory path."; exit 1; }
                CLI_DEST="$2"
                shift 2
                ;;
            -t|--target)
                [[ $# -ge 2 ]] || { err "Option '$1' requires a target prefix."; exit 1; }
                CLI_TARGETS+=("$2")
                ACTION="targets"
                shift 2
                ;;
            -n|--dry-run)
                DRY_RUN=1
                shift
                ;;
            -y|--yes)
                ASSUME_YES=1
                shift
                ;;
            --all)
                ACTION="all"
                shift
                ;;
            --efi)
                ACTION="efi"
                shift
                ;;
            --list)
                ACTION="list"
                shift
                ;;
            --free-space)
                ACTION="free-space"
                shift
                ;;
            --prep-home|--prep-cache)
                ACTION="prep-home"
                shift
                ;;
            *)
                err "Unknown option: '$1' (run with --help for usage)"
                exit 1
                ;;
        esac
    done
}

main() {
    parse_cli_args "$@"
    ensure_root "${ORIG_ARGS[@]}"
    check_dependencies || exit 1
    load_config || exit 1
    resolve_target_user

    init_tty_guard
    trap cleanup_on_interrupt INT TERM
    trap restore_tty EXIT

    case "$ACTION" in
        all)
            run_all_backups
            ;;
        targets)
            local t failures=0
            for t in "${CLI_TARGETS[@]}"; do
                if find_target_spec_by_prefix "$t"; then
                    backup_target_spec "${TGT_PREFIX}:${TGT_MOUNT}:${TGT_HOOK}:${TGT_SNAP_DIR}" || failures=$((failures + 1))
                else
                    failures=$((failures + 1))
                fi
            done
            write_backup_manifest
            (( failures == 0 ))
            ;;
        efi)
            backup_efi
            ;;
        list)
            list_snapshots
            ;;
        free-space)
            free_local_space
            ;;
        prep-home)
            prepare_home_cache_and_trash
            ;;
        "")
            show_menu
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
