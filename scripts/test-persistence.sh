#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
arch=${1:-x86_64}
workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
output=${AXIOM_QEMU_OUTPUT_DIR:-build/$arch}
printf 'AxiomOS saved data' > "$workspace/expected"
printf '%-128s' 'reboot-note' > "$workspace/expected-note"
printf '..serial-verified..' > "$workspace/expected-console"
printf '%0512d' 0 | tr '0' W > "$workspace/expected-sector"
printf '.AxiomOS saved data.' > "$workspace/expected-neighbors"
for kind in ext2 ext3 ext4; do
    disk="$workspace/$kind.img"
    python3 scripts/make-root.py "--arch=$arch" "--kind=$kind" "--output=$disk"
    debugfs -R 'stat /etc/motd' "$disk" 2>/dev/null | rg -q 'Mode: +0444\b'
    for boot in 1 2; do
        note=save
        if [ "$boot" = 2 ]; then note=show; fi
        python3 scripts/run-qemu.py "--arch=$arch" --cpus=1 --test "--output-dir=$output" \
            "--data-write-disk=$disk" "--test-note=$note"
        debugfs -R "dump /etc/persist $workspace/file" "$disk"
        dd if="$workspace/file" of="$workspace/actual" bs=1 skip=4090 count=18 status=none
        cmp "$workspace/expected" "$workspace/actual"
        dd if="$workspace/file" of="$workspace/actual-sector" bs=1 skip=2048 count=512 status=none
        cmp "$workspace/expected-sector" "$workspace/actual-sector"
        dd if="$workspace/file" of="$workspace/actual-neighbors" bs=1 skip=4089 count=20 status=none
        cmp "$workspace/expected-neighbors" "$workspace/actual-neighbors"
        dd if="$workspace/file" of="$workspace/actual-console" bs=1 skip=1020 count=19 status=none
        cmp "$workspace/expected-console" "$workspace/actual-console"
        debugfs -R "dump /etc/user-note $workspace/actual-note" "$disk"
        cmp "$workspace/expected-note" "$workspace/actual-note"
        e2fsck -fn "$disk"
        cp "$output/qemu-boot.log" "$output/qemu-$kind-persist-$boot.log"
    done
done
