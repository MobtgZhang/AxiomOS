#!/usr/bin/env python3
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
FIRMWARE = {
    'x86_64': ('/usr/share/OVMF/OVMF_CODE_4M.fd', '/usr/share/OVMF/OVMF_VARS_4M.fd'),
    'aarch64': ('/usr/share/AAVMF/AAVMF_CODE.fd', '/usr/share/AAVMF/AAVMF_VARS.fd'),
    'riscv64': ('/usr/share/qemu-efi-riscv64/RISCV_VIRT_CODE.fd',
                '/usr/share/qemu-efi-riscv64/RISCV_VIRT_VARS.fd'),
    'loongarch64': ('/usr/share/qemu-efi-loongarch64/QEMU_EFI.fd',
                    '/usr/share/qemu-efi-loongarch64/QEMU_VARS.fd'),
}
MARKERS = ['AXIOM:MENU:READY', 'AXIOM:UEFI:EXITED', 'AXIOM:KERNEL:ENTER', 'AXIOM:MMU:POPULATE-ROLLBACK:PASS',
           'AXIOM:MMU:LEAF:PASS', 'AXIOM:VFS:COPY-OUT-REVOKED:PASS', 'AXIOM:BLOCK:RESET:PASS', 'AXIOM:BLOCK:SMP:PASS',
           'AXIOM:CLOCK:PASS', 'AXIOM:SMP:WORK:PASS',
           'AXIOM:USER:MEMORY:PASS', 'AXIOM:USER:DEMAND:PASS', 'AXIOM:USER:DEMAND-SHARED:PASS',
           'AXIOM:USER:PROTECT:PASS', 'AXIOM:USER:UNMAP:PASS', 'AXIOM:USER:MAP-RANGES:PASS',
           'AXIOM:USER:FILES:PASS', 'AXIOM:USER:HANDLES:PASS', 'AXIOM:USER:SPAWN-IPC:PASS',
           'AXIOM:USER:PROCESS-WAIT:PASS',
           'AXIOM:PMM:PASS', 'AXIOM:HEAP:PASS', 'AXIOM:MMU:ROLLBACK:PASS',
           'AXIOM:VFS:PASS', 'AXIOM:IO:PASS',
           'AXIOM:WAITS:PASS', 'AXIOM:VMA:PASS', 'AXIOM:BUDDY:PASS',
           'AXIOM:EEVDF:PASS', 'AXIOM:RSRC:PASS',
           'AXIOM:DRIVERS:PASS', 'AXIOM:PCI:BIND:PASS', 'AXIOM:PCI:ENTROPY-DMA:PASS', 'AXIOM:PCI:ENTROPY-IRQ:PASS',
           'AXIOM:BLOCK:HARDWARE:PASS', 'AXIOM:ROOT:EXT4:PASS',
           'AXIOM:SMP:HARDWARE:PASS', 'AXIOM:MMU:HARDWARE:PASS',
           'AXIOM:MMU:LEVELS:PASS', 'AXIOM:MMU:HIGH:PASS', 'AXIOM:MMU:FRAGMENTED:PASS',
           'AXIOM:MMU:EMERGENCY-RESERVE:PASS', 'AXIOM:MMU:PRESSURE-RECLAIM:PASS',
           'AXIOM:MMU:GLOBAL-ZERO-RECLAIM:PASS',
           'AXIOM:USER:PREEMPT:PASS', 'AXIOM:USER:YIELD:PASS', 'AXIOM:USER:THREADS:PASS', 'AXIOM:USER:THREAD-JOIN:PASS',
           'AXIOM:USER:MUTEX:PASS',
           'AXIOM:SYNC:PASS',
           'AXIOM:USER:SYSCALL:PASS', 'AXIOM:USER:ISOLATION:PASS',
           'AXIOM:USER:RECLAIM:PASS', 'AXIOM:SCHED:RESIDENT:PASS', 'AXIOM:SCHED:RESIDENT-THREADS:PASS',
           'AXIOM:SCHED:ADMISSION-INBOX:PASS', 'AXIOM:MMU:OWNER-FAULT:PASS', 'AXIOM:MMU:PAGE-DOMAINS:PASS',
           'AXIOM:MMU:OWNER-VIEWS:PASS', 'AXIOM:SCHED:OWNER-THREAD-SYNC:PASS',
           'AXIOM:SCHED:MIXED:PASS', 'AXIOM:KTHREAD:MANAGED-PREEMPT:PASS',
           'AXIOM:SCHED:IDLE-PENDING:PASS', 'AXIOM:PROC:OWNER-LIFECYCLE:PASS', 'AXIOM:PROC:OWNER-WAIT-IPC:PASS',
           'AXIOM:JOBS:OWNER-ADMISSION:PASS', 'AXIOM:KERNEL:READY']


def run(arch, smoke=False, timeout=120, cpus=2, graphic=False, data_write_disk=None, test_note=None,
        test_ext=None, crash_home_sector=None, memory_mib=512, min_usable_mib=0, output_dir=None, x86_avx=False,
        x86_numa=False):
    if not 1 <= cpus <= 64 or timeout <= 0:
        raise SystemExit('cpus must be 1..64 and timeout must be positive')
    if memory_mib <= 0 or not 0 <= min_usable_mib <= memory_mib or (min_usable_mib and not smoke):
        raise SystemExit('memory must be positive; --min-usable-mib requires --test and cannot exceed memory')
    if test_note and (not smoke or data_write_disk is None):
        raise SystemExit('--test-note requires --test and --data-write-disk')
    if test_ext and (not smoke or data_write_disk is None or test_note):
        raise SystemExit('--test-ext requires --test and --data-write-disk and excludes --test-note')
    if (test_ext == 'crash') != (crash_home_sector is not None):
        raise SystemExit('--test-ext=crash requires --crash-home-sector, and vice versa')
    if x86_numa and (arch != 'x86_64' or cpus != 4 or memory_mib % 2):
        raise SystemExit('--x86-numa requires x86_64, four vCPUs and an even RAM size')
    default_directory = ROOT / 'build' / arch
    artifacts = Path(os.environ.get('AXIOM_QEMU_ARTIFACT_DIR', default_directory)).resolve()
    directory = default_directory if output_dir is None else output_dir.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    code, template = FIRMWARE[arch]
    code = os.environ.get('AXIOM_UEFI_CODE', code)
    template = os.environ.get('AXIOM_UEFI_VARS', template)
    esp = artifacts / 'esp.img'
    root = artifacts / 'root.ext4'
    markers = list(MARKERS)
    if x86_numa:
        markers.append('AXIOM:SCHED:FIRMWARE-LOCALITY:PASS')
    if x86_avx:
        if arch != 'x86_64':
            raise SystemExit('--x86-avx requires --arch=x86_64')
        markers.append('AXIOM:CPU:AVX-CONTEXT:PASS')
    if cpus > 1:
        markers.append('AXIOM:USER:SMP:PASS')
        markers.append('AXIOM:SCHED:REMOTE-SPAWN:PASS')
        markers.append('AXIOM:PROC:CROSS-OWNER-WAIT-IPC:PASS')
        markers.append('AXIOM:SCHED:BALANCE:PASS')
        markers.append('AXIOM:SCHED:BALANCE-BUSY:PASS')
        markers.append('AXIOM:MMU:IPI-SHOOTDOWN:PASS')
        markers.append('AXIOM:MMU:REMOTE-RECLAIM:PASS')
        markers.append('AXIOM:MMU:REMOTE-VM:PASS')
        markers.append('AXIOM:MMU:REMOTE-THREAD-STACK:PASS')
        markers.append('AXIOM:VFS:REMOTE-COPY-OUT:PASS')
        markers.append('AXIOM:PROC:REMOTE-LIFECYCLE:PASS')
        markers.append('AXIOM:KTHREAD:MIGRATE:PASS')
        markers.append('AXIOM:KTHREAD:AUTO-MIGRATE:PASS')
        markers.append('AXIOM:USER:MIGRATE:PASS')
        markers.append('AXIOM:VFS:IRQ-REMOTE:PASS')
        markers.append('AXIOM:VFS:REMOTE-OWNER-IRQ:PASS')
    markers.append('AXIOM:KTHREAD:MUTEX:PASS')
    markers.append('AXIOM:KTHREAD:PREEMPT:PASS')
    markers.append('AXIOM:USER:FP-CONTEXT:PASS')
    markers.append('AXIOM:BLOCK:IRQ:PASS')
    markers.append('AXIOM:VFS:IRQ-OPEN:PASS')
    markers.append('AXIOM:VFS:IRQ-MULTIWAIT:PASS')
    markers.append('AXIOM:VFS:IRQ-READ-BATCH:PASS')
    markers.append('AXIOM:VFS:IRQ-WAKE:PASS')
    markers.append('AXIOM:VFS:IRQ-RESCHEDULE:PASS')
    markers.append('AXIOM:BLOCK:ASYNC:PASS')
    markers.append('AXIOM:BLOCK:IRQ-QUEUE:PASS')
    markers.append('AXIOM:BLOCK:IRQ-MULTISECTOR:PASS')
    if data_write_disk is not None:
        disk = data_write_disk.resolve(strict=True)
        if not disk.is_file() or disk.samefile(root) or disk.samefile(esp):
            raise SystemExit('--data-write-disk requires a separate disposable image file')
        root = disk
        with tempfile.TemporaryDirectory() as temporary:
            option = Path(temporary) / 'ext-write.opt'
            option.write_bytes(b'1')
            esp = Path(shutil.copyfile(esp, directory / 'esp-data-write.img'))
            subprocess.run(['mcopy', '-o', '-i', esp, option, '::/axiomos/ext-write.opt'], check=True)
        markers.remove('AXIOM:ROOT:EXT4:PASS')
        markers.append('AXIOM:USER:PERSIST:PASS')
        if test_note == 'save':
            markers.append('AXIOM:VFS:IRQ-WRITE:PASS')
        if test_ext in ('replay', 'recover'):
            markers.append('AXIOM:EXT:REPLAY:PASS')
        if test_ext:
            markers.append('AXIOM:VFS:IRQ-EDIT:PASS')
            if cpus > 1:
                markers.append('AXIOM:VFS:IRQ-EDIT-REMOTE:PASS')
    for path in [code, template, esp, root]:
        if not Path(path).exists():
            raise SystemExit(f'missing {path}; see toolchains/README.md')
    variables = directory / 'uefi-vars.fd'
    shutil.copyfile(template, variables)
    machine = 'q35' if arch == 'x86_64' else 'virt'
    args = [f'qemu-system-{arch}', '-machine', machine, '-m', f'{memory_mib}M', '-smp', str(cpus),
            '-drive', f'if=pflash,format=raw,readonly=on,file={code}',
            '-drive', f'if=pflash,format=raw,file={variables}',
             '-drive', f'if=none,format=raw,file={esp},id=esp,readonly=on',
            '-device', 'virtio-blk-pci,drive=esp', '-no-reboot', '-monitor', 'none']
    backing = root
    if crash_home_sector is not None:
        if not 8 <= crash_home_sector < root.stat().st_size // 512:
            raise SystemExit('crash home sector must be inside the disposable data region')
        config = directory / 'ext-crash.blkdebug'
        config.write_text('[inject-error]\nevent = "write_aio"\niotype = "write"\nerrno = "5"\nimmediately = "on"\n'
                          f'once = "on"\nsector = "{crash_home_sector}"\n')
        backing = f'blkdebug:{config}:{root}'
    args += ['-drive', f'if=none,format=raw,file={backing},id=root,readonly={"on" if data_write_disk is None else "off"}',
             '-device', 'virtio-blk-pci,disable-legacy=on,drive=root',
             '-object', 'rng-builtin,id=entropy', '-device', 'virtio-rng-pci,disable-legacy=on,rng=entropy']
    if arch == 'aarch64':
        args += ['-cpu', 'cortex-a72']
    elif x86_avx:
        args += ['-cpu', 'max']
    if x86_numa:
        for node in range(2):
            args += ['-object', f'memory-backend-ram,id=ram{node},size={memory_mib // 2}M',
                     '-numa', f'node,nodeid={node},cpus={node * 2}-{node * 2 + 1},memdev=ram{node}']
    if not graphic:
        args += ['-display', 'none']
    args += ['-serial', 'stdio']
    print('+', ' '.join(args), flush=True)
    if not smoke:
        return subprocess.call(args, cwd=ROOT)
    log = directory / 'qemu-boot.log'
    result_path = directory / 'qemu-result.json'
    # An interrupted rerun must never leave an older success beside a new log.
    result_path.unlink(missing_ok=True)
    started = time.monotonic()
    outcome = 'timeout'
    console_steps = {
        'save': [(b'save reboot-note', b'saved'),
                 (b'write /etc/persist 1022 serial-verified', b'written'),
                 (b'write /etc/persist 8191 rejected', b'INVALID_ARGUMENT'),
                 (b'write /etc/motd 0 rejected', b'PERMISSION_DENIED')],
        'show': [(b'show', b'reboot-note'),
                 (b'read /etc/persist 1020 19', b'..serial-verified..')],
    }.get(test_note, [])
    dense_path = b'/dense/' + b'x' * 112
    if test_ext == 'create':
        console_steps = [(b'create /etc/transaction-test', b'SUCCESS'),
                         (b'grow /etc/transaction-test 8193', b'SUCCESS'),
                         (b'write /etc/transaction-test 4094 hello', b'written'),
                         (b'create ' + dense_path, b'SUCCESS'),
                         (b'grow ' + dense_path + b' 5', b'SUCCESS'),
                         (b'write ' + dense_path + b' 0 dense', b'written')]
    elif test_ext == 'remove':
        console_steps = [(b'read /etc/transaction-test 4094 5', b'hello'),
                         (b'remove /etc/transaction-test', b'SUCCESS'),
                         (b'read /etc/transaction-test 4094 5', b'NOT_FOUND'),
                         (b'read ' + dense_path + b' 0 5', b'dense'),
                         (b'remove ' + dense_path, b'SUCCESS'),
                         (b'read ' + dense_path + b' 0 5', b'NOT_FOUND')]
    elif test_ext == 'replay':
        console_steps = [(b'show', b'replay-note')]
    elif test_ext == 'crash':
        console_steps = [(b'create /crash/committed', b'IO_ERROR'),
                         (b'create /crash/rejected', b'IO_ERROR'),
                         (b'read /etc/persist 0 5', b'IO_ERROR')]
    elif test_ext == 'recover':
        console_steps = [(b'create /crash/committed', b'ALREADY_EXISTS'),
                         (b'grow /crash/committed 4097', b'SUCCESS'),
                         (b'remove /crash/committed', b'SUCCESS')]
    console_step = 0
    console_start = None
    with log.open('wb') as output:
        process = subprocess.Popen(args, cwd=ROOT, stdin=subprocess.PIPE if console_steps else subprocess.DEVNULL,
                                   stdout=output, stderr=subprocess.STDOUT)
        try:
            while time.monotonic() - started < timeout:
                data = log.read_bytes()
                if b'AXIOM:KERNEL:READY' in data:
                    if console_step < len(console_steps):
                        command, expected = console_steps[console_step]
                        if console_start is None:
                            prompt = data.find(b'axiom> ', console_offset if console_step else 0)
                            if prompt >= 0:
                                console_start = prompt + len(b'axiom> ')
                                process.stdin.write(command + b'\n')
                                process.stdin.flush()
                        elif (expected in data[console_start:].splitlines() and
                              (test_ext != 'crash' or console_step != 0 or
                               b'AXIOM:EXT:IRQ-FAULT:PASS' in data[console_start:])):
                            console_offset = console_start
                            console_step += 1
                            console_start = None
                    else:
                        outcome = 'passed' if (all(m.encode() in data for m in markers) and
                            data.count(b'AXIOM:SMP:AP:ONLINE') == cpus - 1) else 'missing-markers'
                        break
                if b'AxiomOS PANIC:' in data:
                    outcome = 'panic'
                    break
                if process.poll() is not None:
                    outcome = 'qemu-exited'
                    break
                time.sleep(0.1)
        finally:
            if test_ext == 'crash':
                process.kill()
            else:
                process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    data = log.read_bytes()
    usable = re.search(rb'AxiomOS usable pages: 0x([0-9a-fA-F]+)', data)
    usable_pages = int(usable[1], 16) if usable else 0
    if outcome == 'passed' and usable_pages < min_usable_mib * 256:
        outcome = 'insufficient-usable-memory'
    report = {'arch': arch, 'outcome': outcome, 'seconds': round(time.monotonic() - started, 2),
              'cpus_configured': cpus, 'command': args,
              'memory_mib': memory_mib, 'usable_pages': usable_pages,
              'aps_observed': data.count(b'AXIOM:SMP:AP:ONLINE'),
              'markers': {m: m.encode() in data for m in markers}}
    result_path.write_text(json.dumps(report, indent=2) + '\n')
    print(f'{arch}: {outcome}; log: {log}', flush=True)
    if outcome != 'passed':
        print(log.read_text(errors='replace')[-10000:])
        return 1
    return 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--arch', choices=FIRMWARE, default='x86_64')
    parser.add_argument('--test', action='store_true')
    parser.add_argument('--timeout', type=int, default=os.environ.get('AXIOM_QEMU_TIMEOUT', '120'))
    parser.add_argument('--cpus', type=int, default=2)
    parser.add_argument('--memory-mib', type=int, default=512)
    parser.add_argument('--min-usable-mib', type=int, default=0)
    parser.add_argument('--graphic', action='store_true')
    parser.add_argument('--data-write-disk', type=Path, metavar='DISPOSABLE_IMAGE')
    parser.add_argument('--test-note', choices=('save', 'show'))
    parser.add_argument('--test-ext', choices=('create', 'remove', 'replay', 'crash', 'recover'))
    parser.add_argument('--crash-home-sector', type=int)
    parser.add_argument('--output-dir', type=Path, help='place QEMU state and logs in a separate directory')
    parser.add_argument('--x86-avx', action='store_true', help='require the AVX context probe on x86-64')
    parser.add_argument('--x86-numa', action='store_true', help='require two firmware locality domains on x86-64')
    args = parser.parse_args()
    raise SystemExit(run(args.arch, args.test, args.timeout, args.cpus, args.graphic, args.data_write_disk,
                         args.test_note, args.test_ext, args.crash_home_sector, args.memory_mib, args.min_usable_mib,
                         args.output_dir, args.x86_avx, args.x86_numa))
