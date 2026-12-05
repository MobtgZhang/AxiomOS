#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export TMPDIR="${TMPDIR:-$(pwd)/build/tmp}"
mkdir -p "$TMPDIR"
workspace=$(mktemp -d)
trap 'rm -rf "$workspace"' EXIT
mkdir -p "$workspace/tree/etc"
mkdir -p "$workspace/tree/dense"
for entry in $(seq 1 33); do
    name=$(printf '%0112d' "$entry")
    touch "$workspace/tree/dense/$name"
done
alr -n exec -- gprbuild -p -P hosted.gpr ext_transaction_tests.adb
for fixture in ext3 ext4 ext3-multigroup ext4-multigroup; do
    kind=${fixture%%-*}
    image="$workspace/$fixture.img"
    case "$fixture" in
        *-multigroup)
            truncate -s 24M "$image"
            set -- -g 4096
            if [ "$kind" = ext4 ]; then set -- "$@" -O '^flex_bg'; fi
            ;;
        *) truncate -s 16M "$image"; set -- ;;
    esac
    "mkfs.$kind" -q -F -b 4096 -d "$workspace/tree" "$@" "$image"
    printf '%s\n' "$fixture"
    set --
    if [ "$kind" = ext4 ]; then
        journal_bytes=$(debugfs -R 'stat <8>' "$image" 2>/dev/null | awk '/Size: / { print $NF; exit }')
        for logical in 0 "$((journal_bytes / 4096 - 1))" $(seq 1 16); do
            block=$(debugfs -R "bmap <8> $logical" "$image" 2>/dev/null)
            [ "$block" -gt 0 ]
            set -- "$@" "$block"
        done
    fi
    build/hosted/ext_transaction_tests "$image" "$workspace/$fixture-" "$@"
    for action in CREATE GROW REMOVE DIR-GROW; do
        if [ "$fixture" != "$kind" ]; then
            for suffix in '' '-dirty'; do
                cmp -i 16777216 "$image" "$workspace/$fixture-$action$suffix.img"
            done
        fi
        e2fsck -fn "$workspace/$fixture-$action.img"
        e2fsck -p -E journal_only "$workspace/$fixture-$action-dirty.img"
        e2fsck -fn "$workspace/$fixture-$action-dirty.img"
        if [ "$fixture" != "$kind" ]; then
            cmp -i 16777216 "$image" "$workspace/$fixture-$action-dirty.img"
        fi
    done
    if [ "$kind" = ext4 ]; then
        for suffix in '' '-dirty'; do
            for action in CREATE GROW; do
                debugfs -R 'stat /etc/transaction-test' "$workspace/$fixture-$action$suffix.img" 2>/dev/null > "$workspace/stat"
                rg -q 'Flags: 0x80000$' "$workspace/stat"
            done
            debugfs -R 'extents /etc/transaction-test' "$workspace/$fixture-GROW$suffix.img" 2>/dev/null > "$workspace/extents"
            rg -q '^ *0/ *0.*0 *- *31' "$workspace/extents"
        done
        debugfs -R 'extents /etc/transaction-test' "$workspace/$fixture-FRAGMENTED.img" 2>/dev/null > "$workspace/extents"
        [ "$(rg -c '^ *0/ *0' "$workspace/extents")" = 4 ]
        e2fsck -fn "$workspace/$fixture-FRAGMENTED.img"
        e2fsck -fn "$workspace/$fixture-FRAGMENTED-REMOVED.img"
    fi
    for artifact in "$workspace/$fixture-"*.img; do unlink "$artifact"; done
    unlink "$image"
done

touch "$workspace/empty"
for kind in ext3 ext4; do
    image="$workspace/$kind-cross.img"
    truncate -s 24M "$image"
    set --
    if [ "$kind" = ext4 ]; then set -- -O '^flex_bg' -E lazy_itable_init=0; fi
    "mkfs.$kind" -q -F -b 4096 -g 4096 -N 64 "$@" "$image"
    per_group=$(dumpe2fs -h "$image" 2>/dev/null | awk '/Inodes per group/ {print $NF}')
    {
        for entry in $(seq 1 "$((per_group - 10))"); do
            printf 'write %s /fill%s\n' "$workspace/empty" "$entry"
        done
        printf 'write %s /outside-file\n' "$workspace/empty"
    } > "$workspace/other-group.commands"
    debugfs -w -f "$workspace/other-group.commands" "$image" > "$workspace/other-group.log" 2>&1
    inode=$(debugfs -R 'stat /outside-file' "$image" 2>/dev/null | awk '/^Inode:/ {print $2; exit}')
    [ "$inode" -gt "$per_group" ]
    printf '%s cross-group\n' "$kind"
    prefix="$workspace/$kind-cross-"
    build/hosted/ext_transaction_tests "$image" "$prefix" --cross-group
    for action in CREATE GROW REMOVE; do
        e2fsck -fn "$prefix$action.img"
        e2fsck -p -E journal_only "$prefix$action-dirty.img"
        e2fsck -fn "$prefix$action-dirty.img"
    done
    for suffix in '' '-dirty'; do
        grown="$prefix"GROW"$suffix.img"
        inode=$(debugfs -R 'stat /transaction-test' "$grown" 2>/dev/null | awk '/^Inode:/ {print $2; exit}')
        [ "$inode" -gt "$per_group" ]
        block=$(debugfs -R 'bmap /transaction-test 0' "$grown" 2>/dev/null)
        [ "$block" -ge 4096 ]
    done
    for artifact in "$prefix"*.img; do unlink "$artifact"; done
    unlink "$image"
done

printf 'original' > "$workspace/tree/etc/revoke-probe"
printf '\300\073\071\230new-data' > "$workspace/escaped"
cp "$workspace/escaped" "$workspace/payload"
truncate -s 4096 "$workspace/payload"
truncate -s 16M "$workspace/revoke-base.img"
mkfs.ext4 -q -F -b 4096 -d "$workspace/tree" "$workspace/revoke-base.img"
target=$(debugfs -R 'bmap /etc/revoke-probe 0' "$workspace/revoke-base.img" 2>/dev/null)
[ "$target" -gt 0 ]
for scenario in escaped same-transaction later-transaction rewrite; do
    image="$workspace/$scenario.img"
    cp "$workspace/revoke-base.img" "$image"
    {
        echo 'journal_open -c -v 3'
        if [ "$scenario" = same-transaction ]; then
            printf 'journal_write -b %s -r %s %s\n' "$target" "$target" "$workspace/payload"
        else
            printf 'journal_write -b %s %s\n' "$target" "$workspace/payload"
            if [ "$scenario" != escaped ]; then printf 'journal_write -r %s\n' "$target"; fi
            if [ "$scenario" = rewrite ]; then printf 'journal_write -b %s %s\n' "$target" "$workspace/payload"; fi
        fi
        echo 'journal_close'
    } > "$workspace/revoke-commands"
    debugfs -w -f "$workspace/revoke-commands" "$image"
    case "$scenario" in
        escaped|rewrite) expected=$(head -c 8 "$workspace/escaped") ;;
        *) expected=original ;;
    esac
    build/hosted/ext_transaction_tests "$image" "$workspace/$scenario-axiom" --replay "$expected"
    e2fsck -p -E journal_only "$image"
    for candidate in "$image" "$workspace/$scenario-axiom.img"; do
        rm -f "$workspace/replay-content"
        debugfs -R "dump /etc/revoke-probe $workspace/replay-content" "$candidate"
        [ "$(cat "$workspace/replay-content")" = "$expected" ]
        e2fsck -fn "$candidate"
    done
    printf 'JBD2: %s verified\n' "$scenario"
    unlink "$image"
    unlink "$workspace/$scenario-axiom.img"
done
