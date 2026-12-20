#!/usr/bin/env python3
"""fuxi CI extras: add NativeMetal GPU, fuxi-sensord sensor pack, camera HAL and audio HAL
to the staged payload (gpuaddon + trust cache mod 6), then repack the boot image."""
import json
import os
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

DEVICE = Path(__file__).resolve().parents[1]   # .../UniXNU-fuxi
UNIXNU = DEVICE.parent / 'UniXNU'
OS = os.environ.get('OS', 'ios-27.0.1-24A446-v57ap')
RUN_TEMP = Path(os.environ.get('RUNNER_TEMP', '/tmp'))
WORK = Path(os.environ.get('EXTRAS_WORK', str(RUN_TEMP / 'extras')))
WORK.mkdir(parents=True, exist_ok=True)

OUT = UNIXNU / 'out' / 'fuxi' / OS / 'fuxi'
STAGE = OUT / 'payload' / 'stage'
P = STAGE / 'EFI' / 'UniXNU' / 'Payloads'
GPUADDON = P / 'kernel.macho.gpuaddon'
TRUST = P / 'kernel.macho.trustcache'
ADDON_TOOL = UNIXNU / 'scripts' / 'addon-add-dir.py'


def run(cmd, **kw):
    print('+', ' '.join(str(c) for c in cmd), flush=True)
    subprocess.run([str(c) for c in cmd], check=True, **kw)


def add_dir(prefix, src_dir):
    tmp = WORK / 'gpuaddon.tmp'
    if tmp.exists():
        tmp.unlink()
    run([sys.executable, ADDON_TOOL, GPUADDON, tmp, prefix, src_dir])
    tmp.replace(GPUADDON)


def cdhash_of(path):
    r = subprocess.run(['codesign', '-dvvv', str(path)], capture_output=True, text=True)
    m = re.search(r'^CDHash=([0-9a-f]{40})$', r.stderr, re.M)
    if not m:
        raise SystemExit(f'no CDHash for {path}:\n{r.stderr}')
    return m.group(1)


def trust_add(cdhashes):
    """Merge CDHashes into module 6 of payload kernel.macho.trustcache (same layout as scripts/nativetmetal/pack-fox.sh)."""
    tc = TRUST.read_bytes()
    assert struct.unpack_from('<I', tc, 0)[0] == 7
    o6 = struct.unpack_from('<I', tc, 4 + 6 * 4)[0]
    assert struct.unpack_from('<I', tc, o6)[0] == 2
    uuid = tc[o6 + 4:o6 + 20]
    cnt = struct.unpack_from('<I', tc, o6 + 20)[0]
    raw = tc[o6 + 24:o6 + 24 + cnt * 24]
    assert len(tc) == o6 + 24 + cnt * 24, 'trust cache has trailing data'
    h = {raw[i:i + 20]: raw[i:i + 24] for i in range(0, len(raw), 24)}
    for ch in cdhashes:
        hb = bytes.fromhex(ch)
        h[hb] = hb + bytes([2, 0, 0, 0])
    TRUST.write_bytes(tc[:o6] + struct.pack('<I', 2) + uuid + struct.pack('<I', len(h))
                      + b''.join(h[k] for k in sorted(h)))
    print(f'trust mod6 {cnt} -> {len(h)}')


def build_native_metal():
    nm_repo = WORK / 'nm-repo'
    if not nm_repo.is_dir():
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
    # out is .../NativeAdrenoMetal.bundle
    bundle = out / 'NativeAdrenoMetal.bundle'
    if not bundle.is_dir():
        candidates = list(out.rglob('NativeAdrenoMetal.bundle'))
        if not candidates:
            raise SystemExit(f'NativeMetal bundle not found under {out}')
        bundle = candidates[0]
    run(['codesign', '--force', '--sign', '-', '--pagesize', '4096', bundle])
    add_dir('addons/NativeAdrenoMetalNM.bundle', bundle)
    return cdhash_of(bundle / 'NativeAdrenoMetal')


def main():
    cdhashes = []
    # ---- sensors: encrypted pack.bin from the phone (key in Actions secret) ----
    import base64
    pack_b64 = os.environ.get('FUXI_SENSOR_PACK_B64', '').strip()
    pack_key = os.environ.get('FUXI_SENSOR_PACK_KEY', '').strip()
    if pack_b64:
        d = WORK / 'sensors'
        d.mkdir(exist_ok=True)
        (d / 'pack.bin').write_bytes(base64.b64decode(pack_b64))
        add_dir('sensors', d)
        print('added sensors/pack.bin')
    elif pack_key:
        from nacl.secret import SecretBox
        enc = (DEVICE / 'firmware' / 'sensors' / 'pack.bin.enc').read_bytes()
        raw = SecretBox(base64.b64decode(pack_key)).decrypt(enc)
        d = WORK / 'sensors'
        d.mkdir(exist_ok=True)
        (d / 'pack.bin').write_bytes(raw)
        add_dir('sensors', d)
        print('added sensors/pack.bin (%d bytes, decrypted)' % len(raw))

    # ---- camera HAL ----
    cam = WORK / 'camhal'
    run([sys.executable, DEVICE / 'scripts' / 'build-camera-hal.py', cam, 'ios27'])
    camdir = WORK / 'camdir'
    shutil.rmtree(camdir, ignore_errors=True)
    (camdir / 'MediaCapture').mkdir(parents=True)
    mc = cam / 'MediaCapture'
    for f in mc.iterdir():
        if f.is_file():
            shutil.copy2(f, camdir / 'MediaCapture' / f.name)
    add_dir('camera', camdir)
    cdhashes.append(cdhash_of(camdir / 'MediaCapture' / 'ISP.mediacapture'))
    print('added camera/MediaCapture')

    # ---- audio HAL ----
    aud = WORK / 'audhal'
    run([sys.executable, DEVICE / 'scripts' / 'build-audio-hal.py', aud, 'ios27'])
    auddir = WORK / 'auddir'
    shutil.rmtree(auddir, ignore_errors=True)
    auddir.mkdir(parents=True)
    shutil.copytree(aud / 'ShengAudio.driver', auddir / 'ShengAudio.driver')
    add_dir('audio', auddir)
    cdhashes.append(cdhash_of(auddir / 'ShengAudio.driver' / 'ShengAudio'))
    print('added audio/ShengAudio.driver')

    # ---- NativeMetal ----
    if os.environ.get('SKIP_NATIVEMETAL') != '1':
        cdhashes.append(build_native_metal())
        print('added addons/NativeAdrenoMetalNM.bundle')

    trust_add(cdhashes)

    # ---- repack boot image with the updated stage ----
    boot = OUT / 'boot' / 'boot.img'
    newboot = WORK / 'boot-new.img'
    run([sys.executable, DEVICE / 'scripts' / 'repack-bootimg-v4-payload.py',
         '--boot', boot, '--stage', STAGE, '--output', newboot])
    shutil.copyfile(newboot, boot)
    (OUT / 'gpuaddon-extras.json').write_text(json.dumps({'cdhashes': cdhashes,
        'components': ['sensors', 'camera', 'audio', 'nativemetal']}, indent=2))
    print('repacked boot.img with extras')


if __name__ == '__main__':
    main()
