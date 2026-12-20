#!/usr/bin/env python3
"""fuxi CI extras: add NativeMetal GPU, fuxi-sensord sensor pack, camera HAL and audio HAL to
the gpuaddon + owner trust produced by the 'gpu addon and owner trust' step.
Run BEFORE the package step so the boot image embeds everything."""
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
    # 1) UniXNU main builder -> Mesa archives, Rust FFI, Info.plist
    run([sys.executable, builder, '--target', 'ios27', '--source', nm_repo, '--out', out,
         '--mesa-src', unixnu_nm / '.cache' / 'mesa-work',
         '--mesa-arm64e', unixnu_nm / 'build' / 'mesa-tu-ios27',
         '--mesa-host', unixnu_nm / 'build' / 'mesa-compiler-host',
         '--work', unixnu_nm / 'build' / 'native-metal-v2-work-ios27'])
    # 2) device build (scripts/nativemetal/build-fox.py) adds the fuxi fx-*.inc patches
    #    (backlight/BGRA/auto-brightness/rotate/clockquad + shader cache dir constructor)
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
        build_native_metal()

    # recompute owner trust from the final addon (same logic as build-fuxi-gpu-addon.py)
    runtime = load_module('unixnu_build_boot_runtime', UNIXNU / 'scripts' / 'build-boot-runtime.py')
    hashes = runtime.addon_hashes(ADDON, WORK / 'addon-hashes')
    if not hashes:
        raise SystemExit('no CDHashes extracted from gpuaddon')
    new_trust = WORK / 'owner-trust.bundle'
    run([sys.executable, UNIXNU / 'scripts' / 'trust-append-module.py', APPLE_TRUST, new_trust, *hashes])
    shutil.copyfile(new_trust, TRUST)
    print('owner trust rebuilt with %d hashes -> %s' % (len(hashes), TRUST))


if __name__ == '__main__':
    main()
