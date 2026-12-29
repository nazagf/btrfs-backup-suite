#!/usr/bin/env bash
# ==============================================================================
# tests/smoke-test.sh — Non-root Syntax, Config, Unit & Privacy Verification
# ==============================================================================
# Runs without root privileges to validate syntax, CLI flags, config precedence,
# pure helper functions, and absence of hardcoded personal identifiers.
#
# For full kernel-level Btrfs loopback verification, run as root:
#   sudo ./btrfs-restore.sh --test-loop
# ==============================================================================
set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
PASS=0
FAIL=0

TMP_DIR=$(mktemp -d /tmp/btrfs-backup-suite-test.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

ok()   { echo "[PASS] $*"; PASS=$((PASS + 1)); }
fail() { echo "[FAIL] $*" >&2; FAIL=$((FAIL + 1)); }

assert_eq() {
    local actual="$1" expected="$2" label="$3"
    if [[ "$actual" == "$expected" ]]; then
        ok "$label"
    else
        fail "$label (expected: '${expected}', got: '${actual}')"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        ok "$label"
    else
        fail "$label (missing substring: '${needle}' in '${haystack}')"
    fi
}

echo "=== 1. Bash Syntax Checks ==="
for f in \
    "${REPO_ROOT}/btrfs-backup.sh" \
    "${REPO_ROOT}/btrfs-restore.sh" \
    "${REPO_ROOT}/config.conf.example" \
    "${REPO_ROOT}/examples/arch-flat-uki-luks.conf" \
    "${REPO_ROOT}/examples/fedora-standard.conf" \
    "${REPO_ROOT}/examples/simple-home-root.conf" \
    "${REPO_ROOT}/tests/smoke-test.sh"; do
    if bash -n "$f"; then
        ok "bash -n $(basename "$f")"
    else
        fail "bash -n $(basename "$f")"
    fi
done

if command -v shellcheck &>/dev/null; then
    echo ""
    echo "=== 1b. ShellCheck Lint ==="
    if shellcheck -x "${REPO_ROOT}/btrfs-backup.sh" "${REPO_ROOT}/btrfs-restore.sh" "${REPO_ROOT}/tests/smoke-test.sh"; then
        ok "shellcheck passed with zero warnings"
    else
        fail "shellcheck reported issues"
    fi
else
    echo "[SKIP] shellcheck not installed"
fi

echo ""
echo "=== 2. CLI Flags (--help, --version, invalid option) ==="
out_b_help=$("${REPO_ROOT}/btrfs-backup.sh" --help)
assert_contains "$out_b_help" "Incremental Btrfs Backup Manager" "btrfs-backup.sh --help"
out_b_ver=$("${REPO_ROOT}/btrfs-backup.sh" --version)
assert_contains "$out_b_ver" "btrfs-backup.sh 1.0.0" "btrfs-backup.sh --version"

out_r_help=$("${REPO_ROOT}/btrfs-restore.sh" --help)
assert_contains "$out_r_help" "Bare-Metal Btrfs Restore" "btrfs-restore.sh --help"
out_r_ver=$("${REPO_ROOT}/btrfs-restore.sh" --version)
assert_contains "$out_r_ver" "btrfs-restore.sh 1.0.0" "btrfs-restore.sh --version"

if "${REPO_ROOT}/btrfs-backup.sh" --nonexistent-flag >/dev/null 2>&1; then
    fail "btrfs-backup.sh should reject unknown flag"
else
    ok "btrfs-backup.sh rejects unknown flag"
fi

if "${REPO_ROOT}/btrfs-restore.sh" --nonexistent-flag >/dev/null 2>&1; then
    fail "btrfs-restore.sh should reject unknown flag"
else
    ok "btrfs-restore.sh rejects unknown flag"
fi

echo ""
echo "=== 3. Unit Tests — btrfs-backup.sh Pure Helpers ==="
(
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/btrfs-backup.sh"

    # Config loading & precedence
    cat > "${TMP_DIR}/custom.conf" <<'EOF'
BACKUP_DEST="/mnt/from-conf"
BACKUP_SUBDIR="/my-host/"
MAX_EXTERNAL_KEEP=7
BACKUP_TARGETS=(
    "root:/"
    "home:/home:home"
    "data:/srv/data:none:/srv/.snapshots"
)
EOF
    CLI_CONFIG="${TMP_DIR}/custom.conf"
    CLI_DEST=""
    unset BTRFS_BACKUP_DEST || true
    load_config
    [[ "$EXT_MNT" == "/mnt/from-conf" ]] || exit 11
    [[ "$BACKUP_SUBDIR" == "my-host" ]] || exit 12
    [[ "$MAX_EXTERNAL_KEEP" == "7" ]] || exit 13

    BTRFS_BACKUP_DEST="/mnt/from-env"
    load_config
    [[ "$EXT_MNT" == "/mnt/from-env" ]] || exit 14

    CLI_DEST="/mnt/from-cli"
    load_config
    [[ "$EXT_MNT" == "/mnt/from-cli" ]] || exit 15

    # Target parsing
    parse_target_spec "data:/srv/data:none:/srv/.snapshots"
    [[ "$TGT_PREFIX" == "data" && "$TGT_MOUNT" == "/srv/data" && "$TGT_HOOK" == "none" && "$TGT_SNAP_DIR" == "/srv/.snapshots" ]] || exit 16

    parse_target_spec "root:/"
    [[ "$TGT_PREFIX" == "root" && "$TGT_MOUNT" == "/" && "$TGT_HOOK" == "none" && "$TGT_SNAP_DIR" == "/.snapshots" ]] || exit 17

    # Reject invalid prefix (path traversal) & invalid hook
    ! parse_target_spec "../evil:/" 2>/dev/null || exit 18
    ! parse_target_spec "root:/:badhook" 2>/dev/null || exit 19
) && ok "btrfs-backup.sh config precedence & target spec parser" \
  || fail "btrfs-backup.sh unit test subshell failed"

echo ""
echo "=== 4. Unit Tests — btrfs-restore.sh Pure Helpers ==="
(
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/btrfs-restore.sh"

    # UUID validation
    is_valid_uuid "12345678-1234-5678-9abc-def012345678" || exit 21
    ! is_valid_uuid "not-a-uuid" || exit 22

    # fstab parsing
    cat > "${TMP_DIR}/fstab" <<'EOF'
# Sample fstab
UUID=11111111-2222-3333-4444-555555555555  /            btrfs  rw,noatime,compress=zstd:3,subvol=/@            0 0
UUID=11111111-2222-3333-4444-555555555555  /home        btrfs  rw,noatime,compress=zstd:3,subvol=/@home        0 0
UUID=11111111-2222-3333-4444-555555555555  /var/log     btrfs  rw,noatime,compress=zstd:3,subvol=/@log         0 0
UUID=11111111-2222-3333-4444-555555555555  /var/tmp     btrfs  rw,noatime,compress=zstd:3,subvol=/@tmp         0 0
UUID=11111111-2222-3333-4444-555555555555  /.snapshots  btrfs  rw,noatime,compress=zstd:3,subvol=/@snapshots   0 0
UUID=11111111-2222-3333-4444-555555555555  /var/lib/docker btrfs rw,noatime,subvol=/@docker                    0 0
UUID=11111111-2222-3333-4444-555555555555  /swap        btrfs  rw,noatime,subvol=/@swap                        0 0
UUID=ABCD-1234                             /boot/efi    vfat   umask=0077                                      0 2
/swap/swapfile                             none         swap   defaults                                        0 0
EOF

    got_uuid=$(parse_fstab_root_uuid "${TMP_DIR}/fstab")
    [[ "$got_uuid" == "11111111-2222-3333-4444-555555555555" ]] || exit 23

    got_efi=$(detect_efi_mount_from_fstab "${TMP_DIR}/fstab")
    [[ "$got_efi" == "/boot/efi" ]] || exit 24

    got_swap=$(detect_swapfile_from_fstab "${TMP_DIR}/fstab")
    [[ "$got_swap" == "/swap/swapfile" ]] || exit 25

    aux_out=$(parse_fstab_aux_subvolumes "${TMP_DIR}/fstab" "@,@home")
    [[ "$aux_out" == *"@log:/var/log:0755:0"* ]] || exit 26
    [[ "$aux_out" == *"@tmp:/var/tmp:1777:0"* ]] || exit 27
    [[ "$aux_out" == *"@snapshots:/.snapshots:0750:0"* ]] || exit 28
    [[ "$aux_out" == *"@docker:/var/lib/docker:0710:0"* ]] || exit 29
    [[ "$aux_out" == *"@swap:/swap:0755:1"* ]] || exit 30
    [[ "$aux_out" != *"@home:"* ]] || exit 31

    # UUID replacement in fstab
    update_fstab_uuid "${TMP_DIR}/fstab" "11111111-2222-3333-4444-555555555555" "99999999-8888-7777-6666-555555555555"
    [[ "$(parse_fstab_root_uuid "${TMP_DIR}/fstab")" == "99999999-8888-7777-6666-555555555555" ]] || exit 32

    # Kernel cmdline rewriting (plain <-> luks)
    btrfs_u="99999999-8888-7777-6666-555555555555"
    luks_u="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    orig_cmd="rd.luks.name=00000000-0000-0000-0000-000000000000=cryptroot root=UUID=11111111-2222-3333-4444-555555555555 rw rootflags=subvol=@ resume=UUID=11111111-2222-3333-4444-555555555555 resume_offset=12345 quiet"
    plain_cmd=$(update_kernel_cmdline_line "$orig_cmd" "plain" "$btrfs_u" "@" "" "cryptroot" "67890" 1)
    [[ "$plain_cmd" != *"rd.luks"* ]] || exit 33
    [[ "$plain_cmd" == *"root=UUID=${btrfs_u}"* && "$plain_cmd" == *"resume_offset=67890"* && "$plain_cmd" == *"quiet"* ]] || exit 34

    luks_cmd=$(update_kernel_cmdline_line "$plain_cmd" "luks" "$btrfs_u" "@" "$luks_u" "cryptroot" "67890" 1 "systemd")
    [[ "$luks_cmd" == "rd.luks.name=${luks_u}=cryptroot rd.luks.options=${luks_u}=discard "* ]] || exit 35

    bb_cmd=$(update_kernel_cmdline_line "$plain_cmd" "luks" "$btrfs_u" "@" "$luks_u" "cryptroot" "67890" 1 "busybox")
    [[ "$bb_cmd" == "cryptdevice=UUID=${luks_u}:cryptroot:allow-discards "* ]] || exit 41

    # mkinitcpio.conf rewriting (both systemd and busybox hooks)
    cat > "${TMP_DIR}/mkinitcpio-sd.conf" <<'EOF'
HOOKS=(systemd autodetect modconf kms keyboard sd-vconsole block sd-encrypt filesystems)
EOF
    configure_mkinitcpio_hooks "${TMP_DIR}/mkinitcpio-sd.conf" "plain" >/dev/null
    ! grep -q "sd-encrypt" "${TMP_DIR}/mkinitcpio-sd.conf" || exit 36
    configure_mkinitcpio_hooks "${TMP_DIR}/mkinitcpio-sd.conf" "luks" >/dev/null
    grep -q "block sd-encrypt" "${TMP_DIR}/mkinitcpio-sd.conf" || exit 37

    cat > "${TMP_DIR}/mkinitcpio-bb.conf" <<'EOF'
HOOKS=(base udev autodetect modconf kms keyboard keymap block filesystems)
EOF
    configure_mkinitcpio_hooks "${TMP_DIR}/mkinitcpio-bb.conf" "luks" >/dev/null
    grep -q "block encrypt" "${TMP_DIR}/mkinitcpio-bb.conf" || exit 38

    # GRUB default rewriting
    cat > "${TMP_DIR}/grub" <<'EOF'
GRUB_TIMEOUT=5
GRUB_CMDLINE_LINUX="quiet resume=UUID=11111111-2222-3333-4444-555555555555 resume_offset=111"
EOF
    update_grub_default_file "${TMP_DIR}/grub" "luks" "$btrfs_u" "$luks_u" "cryptroot" "54321" 1 >/dev/null
    grep -q "GRUB_CMDLINE_LINUX=\"rd.luks.name=${luks_u}=cryptroot rd.luks.options=${luks_u}=discard quiet resume=UUID=${btrfs_u} resume_offset=54321\"" "${TMP_DIR}/grub" || exit 39

    # systemd-boot entry rewriting
    mkdir -p "${TMP_DIR}/esp/loader/entries"
    cat > "${TMP_DIR}/esp/loader/entries/linux.conf" <<'EOF'
title   Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=UUID=11111111-2222-3333-4444-555555555555 rw rootflags=subvol=@ quiet
EOF
    update_systemd_boot_entries "${TMP_DIR}/esp" "luks" "$btrfs_u" "@" "$luks_u" "cryptroot" "" 1 >/dev/null
    grep -q "^options rd.luks.name=${luks_u}=cryptroot rd.luks.options=${luks_u}=discard root=UUID=${btrfs_u}" "${TMP_DIR}/esp/loader/entries/linux.conf" || exit 40
) && ok "btrfs-restore.sh fstab/UUID/cmdline/mkinitcpio/GRUB/systemd-boot helpers" \
  || fail "btrfs-restore.sh unit test subshell failed"

echo ""
echo "=== 5. Privacy Audit (No Hardcoded Personal Data) ==="
# Ensure no personal identifiers, hardware models, or personal UUIDs leaked into the public repo
LEAK_PATTERNS='HDD EXTERNO|750XFG|Galaxy Book|2203af22-4914|8ef6604f-728a|e96923fa-431f|6cafe6fe-faea|D6DA-A7C5|la-latin1|/home/naza'
if grep -rnE "$LEAK_PATTERNS" \
    "${REPO_ROOT}/btrfs-backup.sh" \
    "${REPO_ROOT}/btrfs-restore.sh" \
    "${REPO_ROOT}/config.conf.example" \
    "${REPO_ROOT}/examples/" \
    "${REPO_ROOT}/README.md" 2>/dev/null; then
    fail "Personal data pattern detected in public repository files!"
else
    ok "Zero personal identifiers, UUIDs, or hardware strings found in public files"
fi

echo ""
echo "========================================"
echo "Summary: ${PASS} passed, ${FAIL} failed"
echo "========================================"
(( FAIL == 0 ))
