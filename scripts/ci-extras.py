#!/usr/bin/env python3
"""fuxi CI extras: add NativeMetal GPU, fuxi-sensord sensor pack, camera HAL, audio HAL,
Apple ID dylib, camera V57 plists and Bluetooth runtime services to the gpuaddon + owner trust.
Runs AFTER the 'root policies' step (OS DMG decrypted) and BEFORE the 'package' step."""
import base64
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

DEVICE = Path(__file__).resolve().parents[1]
UNIXNU = DEVICE.parent / 'UniXNU'
RUN_TEMP = Path(os.environ.get('RUNNER_TEMP', '/tmp'))
WORK = Path(os.environ.get('EXTRAS_WORK', str(RUN_TEMP / 'extras')))
WORK.mkdir(parents=True, exist_ok=True)
ADDON = Path(os.environ.get('GPUADDON') or str(RUN_TEMP / 'gpuaddon.bin'))
TRUST = Path(os.environ.get('OWNER_TRUST') or str(RUN_TEMP / 'owner-trust.bundle'))
APPLE_TRUST = Path(os.environ.get('APPLE_TRUST') or str(RUN_TEMP / 'apple-trust.bundle'))
ADDON_TOOL = UNIXNU / 'scripts' / 'addon-add-dir.py'


def run(cmd, **kw):
    print('+', ' '.join(str(c) for c in cmd), flush=True)
    subprocess.run([str(c) for c in cmd], check=True, **kw)


def add_dir(prefix, src_dir):
    tmp = WORK / 'gpuaddon.tmp'
    if tmp.exists():
        tmp.unlink()
    run([sys.executable, ADDON_TOOL, ADDON, tmp, prefix, src_dir])
    tmp.replace(ADDON)


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# ---------------------------------------------------------------- NativeMetal
def build_native_metal():
    W = DEVICE.parent
    nm_repo = W / 'work' / 'ref' / 'foxnm'
    if not nm_repo.is_dir():
        nm_repo.parent.mkdir(parents=True, exist_ok=True)
        run(['git', 'clone', '-q', 'https://github.com/FoXLinne/NativeMetal.git', nm_repo])
        run(['git', '-C', nm_repo, 'checkout', '-q', '3ecd503b7ec309c5a8fe9100212345f0791092fe'])
        run(['git', '-C', nm_repo, 'apply', '--whitespace=nowarn',
             DEVICE / 'upstream-patches' / 'NativeMetal.patch'])
    unixnu_nm = Path(os.environ.get('NM_UNIXNU', str(UNIXNU)))
    builder = unixnu_nm / 'scripts' / 'build-native-metal-plugin.py'
    out = WORK / 'nm-bundle'
    run([sys.executable, builder, '--target', 'ios27', '--source', nm_repo, '--out', out,
         '--mesa-src', unixnu_nm / '.cache' / 'mesa-work',
         '--mesa-arm64e', unixnu_nm / 'build' / 'mesa-tu-ios27',
         '--mesa-host', unixnu_nm / 'build' / 'mesa-compiler-host',
         '--work', unixnu_nm / 'build' / 'native-metal-v2-work-ios27'])
    nm_ios = W / 'work' / 'nm-ios'
    shutil.rmtree(nm_ios, ignore_errors=True)
    shutil.copytree(DEVICE / 'scripts' / 'nativemetal', nm_ios)
    bf = nm_ios / 'build-fox.py'
    bf.write_text(bf.read_text().replace('/Users/kerfand/UniXNU-Fuxi-iOS27', str(W)))
    cache = W / 'UniXNU' / '.cache' / 'mesa-work'
    cache.parent.mkdir(parents=True, exist_ok=True)
    if cache.is_symlink():
        cache.unlink()
    if not cache.exists():
        cache.symlink_to(unixnu_nm / '.cache' / 'mesa-work')
    mesa_bld = W / 'UniXNU' / 'build' / 'mesa-tu-ios27'
    mesa_bld.parent.mkdir(parents=True, exist_ok=True)
    if mesa_bld.is_symlink():
        mesa_bld.unlink()
    if not mesa_bld.exists():
        mesa_bld.symlink_to(unixnu_nm / 'build' / 'mesa-tu-ios27')
    rsrc = (unixnu_nm / 'build' / 'native-metal-v2-work-ios27' / 'cargo-target'
            / 'arm64e-apple-ios' / 'release' / 'libnative_metal_v2_ffi.a')
    rdst = W / 'work' / 'nm-target-fox' / 'arm64e-apple-ios' / 'release' / 'libnative_metal_v2_ffi.a'
    rdst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(rsrc, rdst)
    run([sys.executable, bf])
    exe = nm_ios / 'out-fox' / 'NativeAdrenoMetal'
    bundle = nm_ios / 'out-fox' / 'NativeAdrenoMetal.bundle'
    shutil.rmtree(bundle, ignore_errors=True)
    bundle.mkdir(parents=True)
    info = out / 'Info.plist'
    if not info.is_file():
        cands = list(out.rglob('Info.plist'))
        if not cands:
            raise SystemExit('NativeMetal Info.plist not found')
        info = cands[0]
    shutil.copyfile(info, bundle / 'Info.plist')
    shutil.copyfile(exe, bundle / 'NativeAdrenoMetal')
    run(['codesign', '--force', '--sign', '-', '--pagesize', '4096', bundle])
    add_dir('addons/NativeAdrenoMetalNM.bundle', bundle)
    print('added addons/NativeAdrenoMetalNM.bundle (device fx build)')


# ---------------------------------------------------------------- OS DMG mount
def mount_os_root():
    ipsw = UNIXNU / 'out' / 'ipsw'
    dmgs = sorted(ipsw.glob('*/*.dmg'), key=lambda p: p.stat().st_size, reverse=True)
    if not dmgs:
        raise RuntimeError('no OS dmg under out/ipsw')
    dmg = dmgs[0]
    print('mounting OS dmg', dmg, flush=True)
    mp = WORK / 'osroot'
    shutil.rmtree(mp, ignore_errors=True)
    mp.mkdir(parents=True)
    subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-noverify', '-noautoopen',
                    '-mountpoint', str(mp), str(dmg)], check=True)
    return mp


def detach_os_root(mp):
    subprocess.run(['hdiutil', 'detach', str(mp)], check=False)


# ---------------------------------------------------------------- Apple ID dylib
def build_appleid(libdir):
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
    w = WORK / 'appleid'
    w.mkdir(parents=True, exist_ok=True)
    tbd = w / 'libMobileGestalt.tbd'
    tbd.write_text("""--- !tapi-tbd
tbd-version: 4
targets: [ arm64e-ios ]
install-name: '/usr/lib/libMobileGestalt.dylib'
current-version: 1
compatibility-version: 1
exports:
  - targets: [ arm64e-ios ]
    symbols: [ _MGCopyAnswer ]
...
""")
    out = w / 'libFuxiAppleID.dylib'
    run(['xcrun', 'clang++', '-target', 'arm64e-apple-ios17.0', '-isysroot', sdk,
         '-dynamiclib', '-O2', '-g0', '-Wall', '-Wextra', '-fobjc-arc',
         '-Wl,-not_for_dyld_shared_cache', '-install_name', '/usr/lib/libFuxiAppleID.dylib',
         DEVICE / 'package' / 'FuxiAppleID.mm', tbd,
         '-framework', 'Foundation', '-framework', 'Security', '-o', out])
    run(['codesign', '--force', '--sign', '-', '--pagesize', '4096',
         '--identifier', 'org.unixnu.fuxi.appleid', out])
    shutil.copy2(out, libdir / 'libFuxiAppleID.dylib')
    print('built libFuxiAppleID.dylib')


# ---------------------------------------------------------------- camera V57 plists
def add_camera_v57(mp):
    src = mp / 'System/Library/PrivateFrameworks/CMCapture.framework/V57'
    if not src.is_dir():
        raise RuntimeError('CMCapture V57 directory not found in OS dmg')
    out = WORK / 'camera-v57'
    shutil.rmtree(out, ignore_errors=True)
    run([sys.executable, DEVICE / 'scripts' / 'sanitize-camera-v57.py',
         '--source', src, '--output', out])
    add_dir('camera-v57', out)
    print('added camera-v57')


# ---------------------------------------------------------------- Bluetooth userspace + firmware
def add_bluetooth(mp):
    bt = DEVICE / 'drivers' / 'QcaBluetooth'
    btroot = WORK / 'bluetooth'
    shutil.rmtree(btroot, ignore_errors=True)
    run([sys.executable, bt / 'tools' / 'build-userland.py', btroot / 'userland',
         '--bluetoothd', mp / 'usr' / 'sbin' / 'bluetoothd', '--os', 'ios27'])
    fw = WORK / 'bt-firmware'
    shutil.rmtree(fw, ignore_errors=True)
    run([sys.executable, DEVICE / 'scripts' / 'stage-bluetooth-firmware.py', fw, '--fetch'])
    return btroot / 'userland', fw


# ---------------------------------------------------------------- main
def lenient_addon_hashes(runtime, addon, work):
    """Like runtime.addon_hashes but extracts each executable's CDHash without codesign --verify --strict
    (the AppSync addon carries Apple binaries whose obsolete resource envelopes fail the strict check)."""
    import struct, zlib
    data = addon.read_bytes()
    if data[:8] != b'NGPUADD2':
        raise RuntimeError('invalid GPU addon')
    hashes = []
    at = 24
    shutil.rmtree(work, ignore_errors=True)
    for _ in range(struct.unpack_from('<I', data, 8)[0]):
        length, mode, size, packed = struct.unpack_from('<IIQQ', data, at)
        at += 24
        name = data[at:at + length - 1].decode()
        at += (length + 7) & ~7
        body = zlib.decompress(data[at:at + packed])
        at += (packed + 7) & ~7
        out = work / name
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(body)
        out.chmod(mode & 0o777)
        if body[:4] in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe'):
            try:
                hashes.append(runtime.bundle_cdhash(out))
            except Exception as e:
                print('WARN no cdhash for', name, e, flush=True)
    cache = work / 'xpc/launchd.plist'
    if cache.is_file():
        sig = cache.with_suffix('.plist.sig')
        if sig.is_file():
            try:
                hashes.append(runtime.bundle_cdhash(cache, ['--detached', str(sig)]))
            except Exception as e:
                print('WARN no cdhash for launchd cache', e, flush=True)
    return sorted(set(hashes))


def main():
    # sensors pack (decrypted from the repo with the Actions secret key)
    pack_key = os.environ.get('FUXI_SENSOR_PACK_KEY', '').strip()
    if pack_key:
        from nacl.secret import SecretBox
        enc = (DEVICE / 'firmware' / 'sensors' / 'pack.bin.enc').read_bytes()
        raw = SecretBox(base64.b64decode(pack_key)).decrypt(enc)
        d = WORK / 'sensors'
        d.mkdir(exist_ok=True)
        (d / 'pack.bin').write_bytes(raw)
        add_dir('sensors', d)
        print('added sensors/pack.bin (%d bytes)' % len(raw))

    # camera HAL
    cam = WORK / 'camhal'
    run([sys.executable, DEVICE / 'scripts' / 'build-camera-hal.py', cam, 'ios27'])
    camdir = WORK / 'camdir'
    shutil.rmtree(camdir, ignore_errors=True)
    (camdir / 'MediaCapture').mkdir(parents=True)
    for f in (cam / 'MediaCapture').iterdir():
        if f.is_file():
            shutil.copy2(f, camdir / 'MediaCapture' / f.name)
    add_dir('camera', camdir)
    print('added camera/MediaCapture')

    # audio HAL
    aud = WORK / 'audhal'
    run([sys.executable, DEVICE / 'scripts' / 'build-audio-hal.py', aud, 'ios27'])
    auddir = WORK / 'auddir'
    shutil.rmtree(auddir, ignore_errors=True)
    auddir.mkdir(parents=True)
    shutil.copytree(aud / 'ShengAudio.driver', auddir / 'ShengAudio.driver')
    add_dir('audio', auddir)
    print('added audio/ShengAudio.driver')

    # NativeMetal GPU driver
    if os.environ.get('SKIP_NATIVEMETAL') != '1':
        try:
            build_native_metal()
        except Exception as e:  # keep going with the remaining extras
            print('WARN NativeMetal failed:', e, flush=True)

    # Apple ID dylib (libMobileGestalt.tbd stub)
    libdir = WORK / 'bluetooth-lib'
    libdir.mkdir(parents=True, exist_ok=True)
    try:
        build_appleid(libdir)
    except Exception as e:
        print('WARN AppleID failed:', e, flush=True)

    # OS-root dependent extras: camera V57 plists + Bluetooth runtime
    mp = None
    bt_lib_added = False
    try:
        mp = mount_os_root()
        try:
            add_camera_v57(mp)
        except Exception as e:
            print('WARN camera-v57 failed:', e, flush=True)
        try:
            userland, fw = add_bluetooth(mp)
            add_dir('bluetooth-bin', userland / 'bin')
            for f in (userland / 'lib').iterdir():
                if f.is_file():
                    shutil.copy2(f, libdir / f.name)
            add_dir('bluetooth-lib', libdir)
            bt_lib_added = True
            fwq = fw / 'firmware' / 'qca'
            if fwq.is_dir():
                add_dir('firmware/qca', fwq)
            print('added bluetooth-bin/bluetooth-lib/firmware/qca')
        except Exception as e:
            print('WARN Bluetooth failed:', e, flush=True)
        try:
            asout = WORK / 'appsync'
            shutil.rmtree(asout, ignore_errors=True)
            run([sys.executable, DEVICE / 'scripts' / 'build-appsync.py', '--unixnu', UNIXNU,
                 '--os-root', mp, '--output', asout])
            for _pl in [x for x in asout.rglob('PlugIns') if x.is_dir()]:
                shutil.rmtree(_pl, ignore_errors=True)
            add_dir('appsync', asout)
            print('added appsync')
        except Exception as e:
            print('WARN AppSync failed:', e, flush=True)
    except Exception as e:
        print('WARN OS dmg mount failed:', e, flush=True)
    finally:
        if mp is not None:
            detach_os_root(mp)
    if not bt_lib_added and libdir.exists() and any(libdir.iterdir()):
        add_dir('bluetooth-lib', libdir)

    # recompute owner trust from the final addon (same logic as build-fuxi-gpu-addon.py)
    runtime = load_module('unixnu_build_boot_runtime', UNIXNU / 'scripts' / 'build-boot-runtime.py')
    try:
        hashes = runtime.addon_hashes(ADDON, WORK / 'addon-hashes')
    except Exception as e:
        print('WARN strict addon_hashes failed (using lenient CDHash scan):', e, flush=True)
        hashes = lenient_addon_hashes(runtime, ADDON, WORK / 'addon-hashes-lenient')
    if not hashes:
        raise SystemExit('no CDHashes extracted from gpuaddon')
    new_trust = WORK / 'owner-trust.bundle'
    run([sys.executable, UNIXNU / 'scripts' / 'trust-append-module.py', APPLE_TRUST, new_trust, *hashes])
    shutil.copyfile(new_trust, TRUST)
    print('owner trust rebuilt with %d hashes -> %s' % (len(hashes), TRUST))


if __name__ == '__main__':
    main()
