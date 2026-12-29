#!/usr/bin/env python3
"""mpv.py [--update | --sources FILE]: puts mpv and the libraries it needs into mpv/, from where the build and the app take them.

They are Homebrew's own builds for macOS 15, whatever macOS this Mac has. scripts/mpv.lock names each one with its version and
checksum, so every build has the same. --update writes that list anew from what Homebrew has today.

The list also names the recipe each was built by, at the commit that belongs to that very build. --sources collects the
recipes and all sources they name in one file, to be offered beside the app as the GPL asks.

What is built here finds libmpv by its full path, so that tests run from anywhere. scripts/bundle.sh gives the app its own."""
import hashlib, io, json, os, re, shutil, subprocess, sys, tarfile, urllib.request
MACOS = "arm64_sequoia"
BUILT_IN = ["fast_float"]  # no library of its own: compiled into libplacebo
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
here, lock = f"{root}/mpv", f"{root}/scripts/mpv.lock"

def get(url, **headers): return urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=120).read()
def run(*args): return subprocess.run(args, check=True, capture_output=True, text=True).stdout

def bottle(name, sha):
    # Homebrew's store hands out what is public to this token.
    data = get(f"https://ghcr.io/v2/homebrew/core/{name.replace('@', '/')}/blobs/sha256:{sha}", Authorization="Bearer QQ==")
    if hashlib.sha256(data).hexdigest() != sha: raise SystemExit(f"{name}: wrong checksum")
    return tarfile.open(fileobj=io.BytesIO(data))

def needs(path): return [l.split(" (")[0].strip() for l in run("otool", "-L", path).splitlines()[1:]]
def is_system(p): return p.startswith(("/usr/lib/", "/System/"))

def unpack(name, sha):
    """The libraries of one package, by their names and other names, its licences and mpv's headers."""
    libraries, links, licences = {}, {}, []
    with bottle(name, sha) as t:
        for m in t.getmembers():
            inside = "/".join(m.name.split("/")[2:])
            base = os.path.basename(inside)
            if re.fullmatch(r"lib/[^/]+\.dylib", inside):
                if m.issym(): links[base] = os.path.basename(m.linkname)
                elif m.isfile(): libraries[base] = t.extractfile(m).read()
            elif m.isfile() and "/" not in inside and re.match(r"(?i)(licen[cs]e|copying|copyright)(?!.*\.cfg$)", base): licences.append((base, t.extractfile(m).read()))
            elif m.isfile() and name == "mpv" and inside.startswith("include/mpv/"):
                os.makedirs(f"{here}/include/mpv", exist_ok=True)
                with open(f"{here}/include/mpv/{base}", "wb") as f: f.write(t.extractfile(m).read())
    return libraries, links, licences

def assemble(find):
    """Copies libmpv and all it needs into mpv/lib. `find` says which package has a name: (version, checksum, recipe)."""
    shutil.rmtree(here, ignore_errors=True)
    os.makedirs(f"{here}/lib"); os.makedirs(f"{here}/licences")
    packages, used, done = {}, {}, {}
    def take(name, library):
        if name not in packages:
            used[name] = find(name)
            packages[name] = unpack(name, used[name][1])
            for base, text in packages[name][2]:
                with open(f"{here}/licences/{name} {base}", "wb") as f: f.write(text)
        libraries, links, _ = packages[name]
        while library in links: library = links[library]
        if library not in libraries: raise SystemExit(f"{name} has no {library}")
        if library in done: return library
        path = done[library] = f"{here}/lib/{library}"
        with open(path, "wb") as f: f.write(libraries[library])
        changes = []
        for p in needs(path):
            base = os.path.basename(p)
            if is_system(p) or base == library or links.get(base) == library: continue
            # @@HOMEBREW_PREFIX@@/opt/NAME/lib/…, @@HOMEBREW_CELLAR@@/NAME/VERSION/lib/…, or beside this one.
            m = re.match(r"@@HOMEBREW_PREFIX@@/opt/([^/]+)/lib/[^/]+$", p) or re.match(r"@@HOMEBREW_CELLAR@@/([^/]+)/[^/]+/lib/[^/]+$", p)
            if not m and not re.match(r"@(rpath|loader_path)/[^/]+$", p): raise SystemExit(f"{library} needs {p}")
            changes += ["-change", p, f"@loader_path/{take(m[1] if m else name, base)}"]
        for p in re.findall(r"cmd LC_RPATH\n.*\n\s+path (.+) \(offset", run("otool", "-l", path)): changes += ["-delete_rpath", p]
        run("install_name_tool", "-id", path, *changes, path)
        run("codesign", "--force", "--sign", "-", path)
        return library
    os.symlink(take("mpv", "libmpv.dylib"), f"{here}/lib/libmpv.dylib")
    libraries_from = len(packages)
    for name in BUILT_IN: used[name] = find(name)
    for path in done.values():
        for p in needs(path)[1:]:
            if not is_system(p) and not (p.startswith("@loader_path/") and os.path.exists(f"{here}/lib/{os.path.basename(p)}")): raise SystemExit(f"{path} still needs {p}")
        if float(re.search(r"minos (\d+\.\d+)", run("vtool", "-show-build", path))[1]) > 15: raise SystemExit(f"{path} is for a later macOS")
    with open(f"{here}/licences/README.txt", "w") as f:
        f.write("Bloodfin plays through mpv. mpv and the libraries below come with it as Homebrew built them. Together they are under the\n"
                "GNU General Public License, version 3; the licence of each is beside this file. Portions of this software are copyright\n"
                "The FreeType Project (https://freetype.org). All rights reserved.\n\n"
                "Where each release can be downloaded, https://github.com/yannkb/bloodfin/releases, there are also Bloodfin's own source\n"
                "and one file with the sources of all that is named here. The recipe by which each was built, with where its source is from:\n\n")
        for name, (version, _, where) in sorted(used.items()): f.write(f"{name} {version}: https://github.com/Homebrew/homebrew-core/blob/{where}\n")
    return used, libraries_from, sum(os.path.getsize(p) for p in done.values()), len(done)

def recipe(where): return get(f"https://raw.githubusercontent.com/Homebrew/homebrew-core/{where}").decode()

def newest(name):
    d = json.loads(get(f"https://formulae.brew.sh/api/formula/{name}.json"))
    v = d["versions"]["stable"] + (f"_{d['revision']}" if d["revision"] else "")
    files = d["bottle"]["stable"]["files"]
    sha, path = (files.get(MACOS) or files["all"])["sha256"], d["ruby_source_path"]
    if sha in recipe(f"{d['tap_git_head']}/{path}"): return v, sha, f"{d['tap_git_head']}/{path}"
    for c in json.loads(get(f"https://api.github.com/repos/Homebrew/homebrew-core/commits?path={path}&per_page=30")):
        if sha in recipe(f"{c['sha']}/{path}"): return v, sha, f"{c['sha']}/{path}"
    raise SystemExit(f"{name}: no recipe names this build")

def sources(known, out):
    """Every address with a checksum, and every git revision, that a recipe names for this version."""
    count = 0
    with tarfile.open(out, "w") as t:
        def add(name, data):
            i = tarfile.TarInfo(name); i.size = len(data); t.addfile(i, io.BytesIO(data))
        for name, (version, sha, where) in sorted(known.items()):
            text = recipe(where)
            if sha not in text: raise SystemExit(f"{name}: {where} is the recipe of another build")
            add(f"{name}/{name}.rb", text.encode())
            text = re.sub(r"(?ms)^  (head|test|bottle) do$.*?^  end$", "", text)
            found = re.findall(r'\burl "([^"]+)"[^\n]*\n(?:(?!.*\burl |\s*end$)[^\n]*\n)*?\s*sha256 "([0-9a-f]{64})"', text)
            named = re.findall(r'\burl "(https://(?:github\.com|code\.videolan\.org)/[^"]+?)(?:\.git)?",\s*(?:tag:\s*"[^"]+",\s*)?revision:\s*"([0-9a-f]{40})"', text)
            first = re.search(r'\burl "([^"]+)"', text)[1]
            if first.removesuffix(".git") not in [u for u, _ in found + named]: raise SystemExit(f"{name}: no checksum for its source, {first}")
            # A patch is an address as above, a file beside the recipes, or stands at the end of the recipe itself.
            files = re.findall(r'^\s*file "(Patches/[^"]+)"', text, re.M)
            for block in re.findall(r"(?ms)^( *patch\b[^\n]*\bdo$.*?^ *end$)", text):
                if not re.search(r'^\s*file "Patches/', block, re.M) and not any(f'"{u}"' in block for u, _ in found): raise SystemExit(f"{name}: a patch whose source isn't clear:\n{block}")
            for f in files: add(f"{name}/{os.path.basename(f)}", get(f"https://raw.githubusercontent.com/Homebrew/homebrew-core/{where.split('/')[0]}/{f}")); count += 1
            for u, s in found:
                data = get(u, **{"User-Agent": "curl/8"})
                if hashlib.sha256(data).hexdigest() != s: raise SystemExit(f"{u}: wrong checksum")
                add(f"{name}/{os.path.basename(u.split('?')[0])}", data); count += 1
            for u, r in named:
                there = f"{u}/archive/{r}.tar.gz" if "github.com" in u else f"{u}/-/archive/{r}/{r}.tar.gz"
                add(f"{name}/{os.path.basename(u)}-{r}.tar.gz", get(there)); count += 1
    print(f"{out}: {count} sources of {len(known)} packages, {os.path.getsize(out) / 1e6:.0f} MB")

def mark(): return hashlib.sha256(b"".join([here.encode(), *(open(p, "rb").read() for p in (os.path.abspath(__file__), lock))])).hexdigest()

def main():
    known = {n: (v, s, w) for n, v, s, w in (l.split() for l in open(lock) if l.strip())} if os.path.exists(lock) else {}
    if sys.argv[1:2] == ["--sources"]: return sources(known, sys.argv[2])
    update = sys.argv[1:] == ["--update"]
    if update: find = newest
    else:
        if os.path.exists(f"{here}/made") and open(f"{here}/made").read() == mark(): return
        find = known.__getitem__
    used, packages, size, count = assemble(find)
    if update:
        with open(lock, "w") as f: f.writelines(f"{n} {v} {s} {w}\n" for n, (v, s, w) in sorted(used.items()))
    with open(f"{here}/made", "w") as f: f.write(mark())
    print(f"mpv {used['mpv'][0]}: {count} libraries from {packages} packages, {size / 1e6:.1f} MB")

main()
