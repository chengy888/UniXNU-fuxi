#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Minimal macOS /var/run/usbmuxd TCP port forwarder (like iproxy) with zero external deps."""
import plistlib, select, socket, struct, sys, threading

def mux_send(s, obj, tag=1):
    body = plistlib.dumps(obj)
    s.sendall(struct.pack('<IIII', 16 + len(body), 1, 8, tag) + body)

def mux_recv(s):
    hdr = b''
    while len(hdr) < 16:
        chunk = s.recv(16 - len(hdr))
        if not chunk: raise EOFError("usbmuxd closed")
        hdr += chunk
    length, ver, msg, tag = struct.unpack('<IIII', hdr)
    body = b''
    while len(body) < length - 16:
        chunk = s.recv(length - 16 - len(body))
        if not chunk: raise EOFError("usbmuxd closed")
        body += chunk
    return plistlib.loads(body)

def list_devices():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect('/var/run/usbmuxd')
    mux_send(s, {'MessageType': 'ListDevices', 'ClientVersionString': 'fuxi', 'ProgName': 'fuxi'})
    resp = mux_recv(s)
    s.close()
    return resp.get('DeviceList', [])

def connect_device(dev_id, port):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect('/var/run/usbmuxd')
    mux_send(s, {
        'MessageType': 'Connect',
        'DeviceID': dev_id,
        'PortNumber': socket.htons(port),
        'ClientVersionString': 'fuxi',
        'ProgName': 'fuxi',
    })
    resp = mux_recv(s)
    if resp.get('Number', -1) != 0:
        s.close()
        raise RuntimeError(f"usbmux connect failed: {resp}")
    return s

def relay(a, b):
    try:
        while True:
            r, _, _ = select.select([a, b], [], [])
            for src in r:
                dst = b if src is a else a
                data = src.recv(65536)
                if not data: return
                dst.sendall(data)
    except Exception:
        pass
    finally:
        for x in (a, b):
            try: x.close()
            except Exception: pass

def main():
    if len(sys.argv) >= 2 and sys.argv[1] == '--list':
        devs = list_devices()
        for d in devs:
            p = d.get('Properties', {})
            print(f"DeviceID={d.get('DeviceID')} Serial={p.get('SerialNumber')} Conn={p.get('ConnectionType')}")
        return
    lport = int(sys.argv[1]) if len(sys.argv) > 1 else 2222
    rport = int(sys.argv[2]) if len(sys.argv) > 2 else 22
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', lport))
    srv.listen(8)
    print(f"usbmux_proxy listening on 127.0.0.1:{lport} -> device:{rport}", flush=True)
    while True:
        cli, _ = srv.accept()
        try:
            devs = [d for d in list_devices() if d.get('Properties', {}).get('ConnectionType') == 'USB']
            if not devs:
                cli.close()
                continue
            mux = connect_device(devs[0]['DeviceID'], rport)
            threading.Thread(target=relay, args=(cli, mux), daemon=True).start()
        except Exception as e:
            print(f"proxy error: {e}", flush=True)
            cli.close()

if __name__ == '__main__':
    main()
