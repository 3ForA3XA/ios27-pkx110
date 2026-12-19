#!/usr/bin/env python3
"""Compile the 13T early screen console with the actual XNU C ABI."""
import json
import os
from pathlib import Path
import runpy
import re
import shutil
import subprocess

from kernel_target import check_object


def main():
    # build-xnu-4k-baseline.sh already validates the EARLY/BOOT_PROGRESS matrix
    # (EARLY=1 needs BOOT_PROGRESS+ArmCpu+ArmDTPlatform; EARLY=0 with
    # BOOT_PROGRESS=1 needs the audited source-storage build). This archive is
    # force-loaded whenever BOOT_PROGRESS=1, so it must also be produced for
    # EARLY=0: the boot console without the early framebuffer/logo path.
    if any(os.environ.get(name) != '1' for name in
           ('XNU_ARM_DT_PLATFORM', 'XNU_ARMCPU')):
        raise SystemExit('boot progress requires ArmDTPlatform and ArmCpu')
    early = os.environ.get('XNU_EARLY_BOOT_PROGRESS') == '1'
    root = Path(__file__).resolve().parents[1]
    compile_command = runpy.run_path(str(root / 'scripts/build-arm-platform.py'))['compile_command']
    recipe = root / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/osfmk/DEVELOPMENT/startup.o.json'
    record = json.loads(recipe.read_text().strip().rstrip(','))
    output = root / 'build/boot-progress'
    output.mkdir(parents=True, exist_ok=True)
    if early:
        subprocess.run(['python3', root / 'scripts/prepare-boot-logo.py',
                        root / '../../../../ipsw/21H461/applelogo@2732~ipad.im4p', output / 'BootLogo.h'], check=True)
    else:
        # EARLY=0: no early framebuffer console, so no logo is ever rendered.
        # BootProgress.c still includes BootLogo.h and compiles render_boot_logo(),
        # but geometry() rejects a 0x0 logo, so a zero-sized placeholder keeps the
        # translation unit building without the iOS18-pinned 21H461 im4p.
        (output / 'BootLogo.h').write_text(
            '// Placeholder: EARLY=0, no early logo drawn.\n'
            '#define BOOT_LOGO_WIDTH 0\n'
            '#define BOOT_LOGO_HEIGHT 0\n'
            '#define BOOT_LOGO_X 0\n'
            '#define BOOT_LOGO_Y 0\n'
            'static const unsigned char boot_logo[] = {0};\n')
    source = root / 'drivers/BootProgress'
    # BootProgress.c, plus RamoopsLog.c (the persistent ramoops log and the timed warm reset: pagani-ramoops,
    # pagani-reset-after, pagani-panic-reset), GunyahWdog.c (pagani-wdog: the hypervisor watchdog that resets a hung
    # kernel; it logs through RamoopsLog) and UfsLog.c (sheng-log: RamoopsLog's snapshots on UFS, the strong boot_log_export_put)
    # when the driver tree has them; all run on the early, IRQ and panic paths.
    names = ['BootProgress']
    if (source / 'RamoopsLog.c').is_file():
        names.append('RamoopsLog')
        for extra in ('GunyahWdog', 'UfsLog', 'WeakDefaults'):
            if (source / f'{extra}.c').is_file():
                names.append(extra)
    for name in ('RamoopsLog', 'GunyahWdog', 'UfsLog', 'WeakDefaults'):
        (output / f'{name}.o').unlink(missing_ok=True)
    objects = []
    for name in names:
        obj = output / f'{name}.o'
        command = compile_command(record, source / f'{name}.c', obj)
        # Bootstrap records disable the hooks; this object supplies their enabled implementation.
        args = iter(command)
        command = []
        for value in args:
            if value == '-D':
                define = next(args)
                if not define.startswith(('XNU_BOOT_PROGRESS=', 'XNU_EARLY_BOOT_PROGRESS=')):
                    command += [value, define]
            elif not value.startswith(('-DXNU_BOOT_PROGRESS=', '-DXNU_EARLY_BOOT_PROGRESS=')):
                command.append(value)
        # Compile the archive translation units with EARLY=1 so early_boot_progress.h
        # declares boot_progress_kernel_exception/root/panic as real function prototypes
        # instead of expanding them to empty macros (which breaks their definitions here).
        # The kernel side itself stays EARLY=0 (defconfig), so no early framebuffer/logo is
        # ever drawn; the placeholder BootLogo.h above is never rendered. This only affects
        # this standalone archive TU's macro view, not the global kernel config.
        command += ['-DXNU_BOOT_PROGRESS=1', '-DXNU_EARLY_BOOT_PROGRESS=1',
                    '-ffreestanding', '-fno-builtin', '-fno-stack-protector', '-mgeneral-regs-only', '-fno-jump-tables',
                    '-I' + str(root / 'drivers/PaganiDarwinBoot/DarwinBootPkg/Driver'), '-I' + str(output)]
        subprocess.run(command, cwd=record['directory'], check=True)
        objects.append(obj)
    entry = output / 'Entry.o'
    # With the kernel's own record: a -target of arm64e-apple-ios assembles a user object (USR00), which the kernel link refuses.
    assembly_record = json.loads((root / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/osfmk/DEVELOPMENT/start.o.json').read_text().strip().rstrip(','))
    subprocess.run(compile_command(assembly_record, source / 'Entry.S', entry), cwd=assembly_record['directory'], check=True)
    for path in (*objects, entry):
        check_object(path.read_bytes(), path.name)
    for obj in objects:
        undefined = subprocess.check_output(['xcrun', 'nm', '-u', obj], text=True)
        if any(name in undefined for name in ('_memset', '_memcpy', '_bzero', 'stack_chk', 'chkstk')):
            raise SystemExit(f'{obj.name}: early console unexpectedly depends on a compiler runtime helper: ' + undefined)
        assembly = subprocess.check_output([shutil.which('llvm-objdump') or '/opt/homebrew/opt/llvm/bin/llvm-objdump', '-d', '--no-show-raw-insn', '--no-leading-addr', obj], text=True)
        if re.search(r'\b(?:[qds][0-9]+|v[0-9]+\.[0-9a-z]+)\b', assembly):
            raise SystemExit(f'{obj.name}: early/IRQ console unexpectedly uses FP/SIMD registers')
    archive = output / 'libBootProgress.a'
    archive.unlink(missing_ok=True)
    subprocess.run(['xcrun', 'ar', 'rcs', archive, *objects, entry], check=True)
    print(archive)


if __name__ == '__main__':
    main()
