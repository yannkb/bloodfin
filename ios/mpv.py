#!/usr/bin/env python3
"""Fetches mpv and what it needs, built for iOS by MPVKit, into build/mpv. Each file has to match the checksum in MPVKit's
Package.swift. Xcode could do this by itself, but its download hung."""
import hashlib, io, os, re, shutil, sys, urllib.request, zipfile
from concurrent.futures import ThreadPoolExecutor
VERSION = "1.1.1"
LEFT_OUT = {"Libsmbclient", "Libluajit"}  # network shares, and scripts, which are only for macOS
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "build", "mpv")
if os.path.exists(f"{here}/{VERSION}"): sys.exit()
get = lambda url: urllib.request.urlopen(url, timeout=120).read()
listing = get(f"https://raw.githubusercontent.com/mpvkit/MPVKit/{VERSION}/Package.swift").decode()
parts = [p for p in re.findall(r'\.binaryTarget\(\s*name: "([^"]+)",\s*url: "([^"]+)",\s*checksum: "([0-9a-f]{64})"', listing) if not p[0].endswith("-GPL") and p[0] not in LEFT_OUT]
def fetch(part):
    name, url, want = part
    data = get(url)
    if hashlib.sha256(data).hexdigest() != want: raise SystemExit(f"{name}: wrong checksum")
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        for n in z.namelist():
            m = re.match(r"[^/]+\.xcframework/(ios-arm64|ios-arm64_x86_64-simulator|ios-arm64-simulator)/(.+)", n)
            if not m or n.endswith("/"): continue
            to = os.path.normpath(os.path.join(here, "iphonesimulator" if "simulator" in m[1] else "iphoneos", m[2]))
            if not to.startswith(here + os.sep): raise SystemExit(f"{name}: bad path {n}")
            os.makedirs(os.path.dirname(to), exist_ok=True)
            with z.open(n) as a, open(to, "wb") as b: shutil.copyfileobj(a, b)
    return name
with ThreadPoolExecutor(6) as pool: names = list(pool.map(fetch, parts))
open(f"{here}/{VERSION}", "w").write("\n".join(names) + "\n")
print(len(names), "libraries")
