#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
arch=${1:-x86_64}
workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
output=${AXIOM_QEMU_OUTPUT_DIR:-build/$arch}
export LC_ALL=C
touch "$workspace/empty"
for fixture in ext3 ext4 ext3-multigroup ext4-multigroup; do
    kind=${fixture%%-*}
    image="$workspace/$fixture.img"
    set --
    if [ "$fixture" != "$kind" ]; then set -- --test-multigroup; fi
    python3 scripts/make-root.py "--arch=$arch" "--kind=$kind" "--output=$image" "$@"
    debugfs -w -R 'mkdir /crash' "$image"
    block=$(debugfs -R 'bmap /crash 0' "$image" 2>/dev/null)
    test "$block" -gt 0
    if [ "$fixture" != "$kind" ]; then
        per_group=$(dumpe2fs -h "$image" 2>/dev/null | awk '/^Inodes per group:/ {print $NF}')
        free=$(dumpe2fs "$image" 2>/dev/null | awk '/^Group 0:/ {group_zero=1} group_zero && /free blocks, .* free inodes/ {print $4; exit}')
        test "$block" -lt 4096
        test "$free" -gt 0
        for entry in $(seq 1 "$((free + 1))"); do
            printf 'write %s /fill%s\n' "$workspace/empty" "$entry"
        done > "$workspace/fill.cmd"
        debugfs -w -f "$workspace/fill.cmd" "$image" > "$workspace/fill.log" 2>&1
        inode=$(debugfs -R "stat /fill$((free + 1))" "$image" 2>/dev/null | awk '/^Inode:/ {print $2; exit}')
        test "$inode" -gt "$per_group"
    fi
    dd if="$image" of="$workspace/dir-before" bs=4096 skip="$block" count=1 status=none
    python3 scripts/run-qemu.py "--arch=$arch" --cpus=1 --test "--output-dir=$output" "--data-write-disk=$image" \
        --test-ext=crash "--crash-home-sector=$((block * 8))"
    cp "$output/qemu-boot.log" "$output/qemu-$fixture-crash.log"
    dumpe2fs -h "$image" > "$workspace/dirty-superblock"
    if ! rg -q '^Filesystem features:.*\bneeds_recovery\b' "$workspace/dirty-superblock"; then
        cat "$workspace/dirty-superblock" >&2
        exit 1
    fi
    dd if="$image" of="$workspace/dir-after" bs=4096 skip="$block" count=1 status=none
    cmp "$workspace/dir-before" "$workspace/dir-after"
    if [ "$fixture" != "$kind" ]; then
        clone="$workspace/$fixture-replay-check.img"
        cp "$image" "$clone"
        e2fsck -p -E journal_only "$clone"
        inode=$(debugfs -R 'stat /crash/committed' "$clone" 2>/dev/null | awk '/^Inode:/ {print $2; exit}')
        test "$inode" -gt "$per_group"
        e2fsck -fn "$clone"
    fi
    python3 scripts/run-qemu.py "--arch=$arch" --cpus=1 --test "--output-dir=$output" \
        "--data-write-disk=$image" --test-ext=recover
    debugfs -R 'stat /crash/rejected' "$image" 2>&1 | rg -q 'File not found'
    e2fsck -fn "$image"
    cp "$output/qemu-boot.log" "$output/qemu-$fixture-recover.log"
done
