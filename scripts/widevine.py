#!/usr/bin/env python3
#
# SPDX-FileCopyrightText: 2026 António Sarmento
# SPDX-License-Identifier: Apache-2.0
#
# Optional Widevine L3 for the GPD XD+.
#
# The ROM ships no Widevine engine: it is a closed Google binary, and the ROM
# carries none it cannot redistribute. Its DRM front service answers "Widevine
# unsupported" until an engine is installed under /data/vendor/widevine, which
# init bind-mounts over /vendor/lib64/widevine at boot.
#
# Android's policy forbids running code from /data, so the ROM's own SELinux
# policy cannot let the front load the engine. install therefore also adds a
# KernelSU module whose only content is that one rule, applied at boot.
#
# This script fetches the engine from Microsoft's own copy of it: the arm64
# vendor image of Windows Subsystem for Android 2407.40000.4.0 (Android 13),
# served by Microsoft's update service. It range-reads only vendor.vhdx (~23 MB)
# out of the 1.4 GB package, extracts three libraries with 7-Zip, and refuses them
# unless they match the hashes pinned below.
#
# Usage:
#   widevine.py fetch   [DIR]   download and verify into DIR (default ./widevine)
#   widevine.py install [DIR]   copy DIR's libraries to the device over adb (root)
#   widevine.py remove          delete them from the device
#
# Needs python3, 7z (p7zip) and adb. Set ANDROID_SERIAL if several devices are
# attached. Install and remove need KernelSU root: adbd running as root, or `su`.
# L3 only: software crypto, SD-class streams. Reboot after install or remove.

import html
import io
import os
import shutil
import ssl
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from hashlib import sha256
from xml.dom import minidom

ENGINE = {
    "libwvhidl.so": "a7549cf8bd067c6833ebe1e3f2f5d7ac780d3469913ba37a5b7995c344d2a1a7",
    "android.hardware.drm@1.4.so": "22144cf9531bd395d293b62b0cfc958cd196d7cfdf011c0d9bfcd395b47e43b6",
    # Open-source protobuf the engine links; Android 16's vendor no longer has it.
    "libprotobuf-cpp-lite-3.9.1.so": "c14b688d655f6122f9b65307b2e4d7a6bfb9059326945d30ef085e2e26d9367d",
}
WSA_BUNDLE = "MicrosoftCorporationII.WindowsSubsystemForAndroid_2407.40000.4.0_neutral_~_8wekyb3d8bbwe"
WSA_ARM64 = "WsaPackage_2407.40000.4.0_ARM64_Release-Nightly.msix"
WSA_CATEGORY = "858014f3-3934-4abe-8078-4aa193e74ca8"
FE3 = "https://fe3.delivery.mp.microsoft.com/ClientWebService/client.asmx"

# The Windows Update request bodies come from MagiskOnWSALocal (AGPL-3.0), fetched
# at run time from a pinned commit rather than copied into this repository.
TEMPLATE_URL = "https://raw.githubusercontent.com/LSPosed/MagiskOnWSALocal/10659d90b6133b3a3138fd780f272b6869346c39/xml/{}"
TEMPLATES = {
    "GetCookie.xml": "e1d3b4cf74cdd2b0ebbc2c02375c2711bf0dfd4cbb684c1d41635cf015061ff8",
    "WUIDRequest.xml": "eb50fb78a282fd7236826814590ede5c5a0bad198561f6b075877ce91c060314",
    "FE3FileUrl.xml": "a264ec6e834daa62d050da880aee95db142424f6cc917f3fa9bd52325f8fa1da",
}

DEVICE_DIR = "/data/vendor/widevine"
HAL_SERVICE = "vendor.drm-widevine-hal-1-3"
KSUD = "/data/adb/ksud"
MODULE_ID = "xdplus_widevine"
MODULE_PROP = f"""id={MODULE_ID}
name=XD+ Widevine engine policy
version=1
versionCode=1
author=gpd-xdplus-customrom
description=Lets the ROM's DRM front load the user-installed Widevine engine from {DEVICE_DIR}.
"""
# The engine is labelled widevine_engine_file by the ROM; executing it is the
# one permission the ROM's build-time policy may not grant.
SEPOLICY_RULE = "allow hal_drm_widevine widevine_engine_file file execute\n"


def die(msg):
    sys.stderr.write(f"widevine: {msg}\n")
    sys.exit(1)


def get(url):
    return urllib.request.urlopen(url, timeout=60).read()


def soap(url, body):
    # FE3 chains to a Microsoft root most trust stores lack; only the file URL
    # comes from it, and the payload is checked against pinned hashes.
    req = urllib.request.Request(url, data=body.encode(),
                                 headers={"Content-Type": "application/soap+xml; charset=utf-8"})
    return urllib.request.urlopen(req, context=ssl._create_unverified_context(), timeout=60).read().decode()


def templates():
    out = {}
    for name, digest in TEMPLATES.items():
        data = get(TEMPLATE_URL.format(name))
        if sha256(data).hexdigest() != digest:
            die(f"{name} changed upstream; refusing it")
        out[name] = data.decode()
    return out


def bundle_url():
    t = templates()
    doc = minidom.parseString(soap(FE3, t["GetCookie.xml"].format("")))
    cookie = doc.getElementsByTagName("EncryptedData")[0].firstChild.nodeValue
    doc = minidom.parseString(html.unescape(soap(FE3, t["WUIDRequest.xml"].format("", cookie, WSA_CATEGORY, "Retail"))))
    names = {}
    for u in doc.getElementsByTagName("ExtendedUpdateInfo")[0].getElementsByTagName("Update"):
        files = u.getElementsByTagName("Xml")[0].getElementsByTagName("File")
        for f in files:
            if f.hasAttribute("InstallerSpecificIdentifier") and f.hasAttribute("FileName"):
                names[u.getElementsByTagName("ID")[0].firstChild.nodeValue] = f.attributes["InstallerSpecificIdentifier"].value
    for u in doc.getElementsByTagName("NewUpdates")[0].getElementsByTagName("UpdateInfo"):
        x = u.getElementsByTagName("Xml")[0]
        uid = u.getElementsByTagName("ID")[0].firstChild.nodeValue
        if not x.getElementsByTagName("SecuredFragment") or names.get(uid) != WSA_BUNDLE:
            continue
        ident = x.getElementsByTagName("UpdateIdentity")[0]
        body = t["FE3FileUrl.xml"].format("", ident.attributes["UpdateID"].value,
                                          ident.attributes["RevisionNumber"].value, "Retail")
        for loc in minidom.parseString(soap(FE3 + "/secured", body)).getElementsByTagName("FileLocation"):
            url = loc.getElementsByTagName("Url")[0].firstChild.nodeValue
            if len(url) != 99:  # the 99-character URL is the block map, not the package
                return url
    die("Microsoft's update service no longer lists WSA 2407.40000.4.0")


class RangeFile(io.RawIOBase):
    """A read-only, seekable view of [offset, offset+size) of a remote file."""

    def __init__(self, url, offset=0, size=None):
        self.url, self.offset, self.pos = url, offset, 0
        if size is None:
            req = urllib.request.Request(url, method="HEAD")
            size = int(urllib.request.urlopen(req, timeout=60).headers["Content-Length"]) - offset
        self.size = size

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, pos, whence=0):
        self.pos = {0: pos, 1: self.pos + pos, 2: self.size + pos}[whence]
        return self.pos

    def readinto(self, buf):
        n = min(len(buf), self.size - self.pos)
        if n <= 0:
            return 0
        start = self.offset + self.pos
        req = urllib.request.Request(self.url, headers={"Range": f"bytes={start}-{start + n - 1}"})
        data = urllib.request.urlopen(req, timeout=120).read()
        buf[:len(data)] = data
        self.pos += len(data)
        return len(data)


def stored_member(url, outer, name):
    """RangeFile over an uncompressed zip member, read in place."""
    info = outer.getinfo(name)
    if info.compress_type != zipfile.ZIP_STORED:
        die(f"{name} is compressed; cannot read it in place")
    head = RangeFile(url, info.header_offset, 30).read(30)
    data_start = info.header_offset + 30 + int.from_bytes(head[26:28], "little") + int.from_bytes(head[28:30], "little")
    return RangeFile(url, data_start, info.compress_size)


def fetch(dest):
    if not shutil.which("7z"):
        die("7z (p7zip) is required")
    os.makedirs(dest, exist_ok=True)
    print("asking Microsoft's update service for the WSA package ...")
    url = bundle_url()
    bundle = zipfile.ZipFile(io.BufferedReader(RangeFile(url), 1 << 20))
    msix = zipfile.ZipFile(io.BufferedReader(stored_member(url, bundle, WSA_ARM64), 1 << 20))
    with tempfile.TemporaryDirectory() as tmp:
        vhdx = os.path.join(tmp, "vendor.vhdx")
        print("downloading the arm64 vendor image (~23 MB) ...")
        with msix.open("vendor.vhdx") as src, open(vhdx, "wb") as out:
            shutil.copyfileobj(src, out, 1 << 20)
        subprocess.run(["7z", "e", "-y", f"-o{tmp}", vhdx] + [f"lib64/{n}" for n in ENGINE],
                       check=True, stdout=subprocess.DEVNULL)
        for name, digest in ENGINE.items():
            path = os.path.join(tmp, name)
            if not os.path.isfile(path) or sha256(open(path, "rb").read()).hexdigest() != digest:
                die(f"{name} does not match the pinned hash; nothing written")
        for name in ENGINE:
            shutil.copy(os.path.join(tmp, name), os.path.join(dest, name))
    print(f"verified engine in {dest}")


def adb(*args, check=True):
    return subprocess.run(["adb", *args], check=check, capture_output=True, text=True).stdout.strip()


def root_shell(cmd):
    if adb("shell", "id", "-u") == "0":
        return adb("shell", cmd)
    return adb("shell", "su", "-c", f"'{cmd}'")


def module_zip():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("module.prop", MODULE_PROP)
        z.writestr("sepolicy.rule", SEPOLICY_RULE)
    return buf.getvalue()


def install(src):
    for name, digest in ENGINE.items():
        path = os.path.join(src, name)
        if not os.path.isfile(path) or sha256(open(path, "rb").read()).hexdigest() != digest:
            die(f"{path} missing or not the verified engine; run fetch first")
    if root_shell(f"[ -x {KSUD} ] && echo ok") != "ok":
        die("KernelSU not found: the engine needs its policy module to load")
    for name in ENGINE:
        adb("push", os.path.join(src, name), f"/data/local/tmp/{name}")
    files = " ".join(ENGINE)
    root_shell(f"mkdir -p {DEVICE_DIR} && cd /data/local/tmp && cp {files} {DEVICE_DIR}/ && rm {files}"
               f" && chmod 0644 {DEVICE_DIR}/* && restorecon -R {DEVICE_DIR}")
    with tempfile.NamedTemporaryFile(suffix=".zip") as f:
        f.write(module_zip())
        f.flush()
        adb("push", f.name, "/data/local/tmp/xdplus_widevine.zip")
    out = root_shell(f"{KSUD} module install /data/local/tmp/xdplus_widevine.zip; echo rc=$?;"
                     " rm /data/local/tmp/xdplus_widevine.zip")
    if "rc=0" not in out:
        die(f"KernelSU module install failed:\n{out}")
    print("installed; reboot to load it")


def remove():
    root_shell(f"rm -f {' '.join(DEVICE_DIR + '/' + n for n in ENGINE)}")
    root_shell(f"[ -x {KSUD} ] && {KSUD} module uninstall {MODULE_ID}")
    print("removed; reboot to unload it")


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    arg = sys.argv[2] if len(sys.argv) > 2 else "widevine"
    if cmd == "fetch":
        fetch(arg)
    elif cmd == "install":
        install(arg)
    elif cmd == "remove":
        remove()
    else:
        die("usage: widevine.py fetch|install [DIR] | remove")


main()
