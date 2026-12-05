#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
arch=${1:-x86_64}
workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
output=${AXIOM_QEMU_OUTPUT_DIR:-build/$arch}
touch "$workspace/empty"
{
    printf 'mkdir /dense\n'
    for entry in $(seq 1 33); do
        printf 'write %s /dense/%0112d\n' "$workspace/empty" "$entry"
    done
} > "$workspace/dense.cmd"
for kind in ext3 ext4; do
    image="$workspace/$kind.img"
    python3 scripts/make-root.py "--arch=$arch" "--kind=$kind" "--output=$image"
    debugfs -w -f "$workspace/dense.cmd" "$image" > "$workspace/dense.log" 2>&1
    debugfs -R 'stat /dense' "$image" 2>/dev/null | rg -q 'Size: 4096$'
    for action in create remove; do
        cpus=1
        if [ "$action" = create ]; then cpus=4; fi
        python3 scripts/run-qemu.py "--arch=$arch" "--cpus=$cpus" --test "--output-dir=$output" \
            "--data-write-disk=$image" "--test-ext=$action"
        e2fsck -fn "$image"
        debugfs -R 'stat /dense' "$image" 2>/dev/null | rg -q 'Size: 8192$'
    done
    block=$(debugfs -R 'bmap /etc/user-note 0' "$image" 2>/dev/null)
    printf '%-128s' 'replay-note' > "$workspace/expected"
    cp "$workspace/expected" "$workspace/payload"
    truncate -s 4096 "$workspace/payload"
    option=''
    if [ "$kind" = ext4 ]; then option=' -c'; fi
    printf 'journal_open%s\njournal_write -b %s %s\njournal_close\n' \
        "$option" "$block" "$workspace/payload" > "$workspace/debugfs.cmd"
    debugfs -w -f "$workspace/debugfs.cmd" "$image"
    python3 scripts/run-qemu.py "--arch=$arch" --cpus=1 --test "--output-dir=$output" \
        "--data-write-disk=$image" --test-ext=replay
    rm -f "$workspace/actual"
    debugfs -R "dump /etc/user-note $workspace/actual" "$image"
    cmp "$workspace/expected" "$workspace/actual"
    e2fsck -fn "$image"
done
