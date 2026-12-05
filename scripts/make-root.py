#!/usr/bin/env python3
"""Create the native EXT4 system volume, separate from the FAT UEFI ESP."""
from pathlib import Path
import argparse
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def make(arch, kind='ext4', output=None, test_multigroup=False):
    directory = ROOT / 'build' / arch
    tree = directory / 'root-tree'
    for name in ('bin', 'etc', 'boot', 'tmp', 'dev'):
        (tree / name).mkdir(parents=True, exist_ok=True)
    (tree / 'etc/motd').write_bytes(b'AxiomOS Ada kernel\n')
    (tree / 'boot/filesystem').write_bytes(f'{kind.upper()} native root\n'.encode())
    (tree / 'etc/persist').write_bytes(b'.' * 8192)
    (tree / 'etc/block-wait').write_bytes(b'.' * 4096 + b'+' * 4096)
    (tree / 'etc/user-note').write_bytes(b' ' * 128)
    for name in ('init', 'isolation-probe', 'memory-probe', 'unmap-probe', 'preempt-probe',
                 'shared-preempt-probe', 'persist-probe', 'block-wait-probe'):
        (tree / 'bin' / name).write_bytes((directory / f'{name}.elf').read_bytes())
    disk = output if output is not None else directory / 'root.ext4'
    with disk.open('wb') as output:
        output.truncate((24 if test_multigroup else 64) * 1024 * 1024)
    geometry = ['-g', '4096', '-N', '128'] if test_multigroup else []
    if test_multigroup and kind == 'ext4':
        geometry += ['-O', '^flex_bg', '-E', 'lazy_itable_init=0']
    subprocess.run([f'mkfs.{kind}', '-q', '-F', '-b', '4096', '-L', 'AxiomOS',
                    *geometry, '-d', str(tree), str(disk)], check=True)
    permissions = {'motd': '0100444', 'persist': '0100666', 'user-note': '0100666'}
    subprocess.run(['debugfs', '-w', '-f', '/dev/stdin', str(disk)], text=True,
                   input=''.join(f'set_inode_field /etc/{name} mode {mode}\n'
                                 for name, mode in permissions.items()), check=True,
                   stdout=subprocess.DEVNULL)
    return disk


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--arch', required=True)
    parser.add_argument('--kind', choices=('ext2', 'ext3', 'ext4'), default='ext4')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--test-multigroup', action='store_true')
    args = parser.parse_args()
    if args.kind != 'ext4' and args.output is None:
        parser.error('--output is required for EXT2/3')
    if args.test_multigroup and (args.kind == 'ext2' or args.output is None):
        parser.error('--test-multigroup requires EXT3/4 and --output')
    print(make(args.arch, args.kind, args.output, args.test_multigroup))
