#!/usr/bin/env python3
"""Collect the source code and licences for the FSL parts bundled in std2sub.app.

FSL's licence lets the bundled FSL tools be passed on free of charge only if
"all original and amended source code is included in any transmitted product".
This script finds which conda package every bundled binary or library comes
from, downloads the exact source of each FSL package from Oxford's GitLab and
copies the licence texts of the other runtime libraries.

usage: bundle_sources.py <FSLDIR> <bundled fsl dir> <output dir> <cache dir>
"""
import glob
import json
import os
import re
import shutil
import sys
import tarfile
import urllib.request

# Header-only / build-system FSL packages compiled into the binaries
EXTRA_FSL = ["fsl-armawrap", "fsl-base"]
BENCH = "/tests/benchmarks/"
# FSL data shipped with the app (templates, Harvard-Oxford atlases)
FSL_DATA = ["fsl-data_standard", "fsl-data_atlases"]
# Where to get the source of non-FSL runtime libraries
UPSTREAM = {
    "libcxx": "https://github.com/llvm/llvm-project/releases/tag/llvmorg-{v}",
    "llvm-openmp": "https://github.com/llvm/llvm-project/releases/tag/llvmorg-{v}",
    "libgfortran5": "https://ftp.gnu.org/gnu/gcc/gcc-{v}/",
    "libopenblas": "https://github.com/OpenMathLib/OpenBLAS/releases/tag/v{v}",
    "libzlib": "https://github.com/madler/zlib/releases/tag/v{v}",
}


def main(fsldir, bundled, out, cache):
    metas = []
    for f in glob.glob(os.path.join(fsldir, "conda-meta", "*.json")):
        with open(f) as fh:
            metas.append(json.load(fh))
    by_file = {p: m for m in metas for p in m.get("files", [])}
    by_name = {m["name"]: m for m in metas}

    used = {}
    for sub in ("bin", "lib"):
        for f in sorted(os.listdir(os.path.join(bundled, sub))):
            if os.path.islink(os.path.join(bundled, sub, f)):
                continue
            m = by_file.get(f"{sub}/{f}")
            if m is None:
                sys.exit(f"!! no conda package found for {sub}/{f}")
            used.setdefault(m["name"], (m, []))[1].append(f"{sub}/{f}")
    for n in EXTRA_FSL:
        used.setdefault(n, (by_name[n], ["(compiled into the binaries)"]))

    os.makedirs(cache, exist_ok=True)
    src_dir = os.path.join(out, "fsl-source")
    lic_dir = os.path.join(out, "third-party")
    os.makedirs(src_dir, exist_ok=True)
    os.makedirs(lic_dir, exist_ok=True)

    fsl_rows, other_rows, trimmed = [], [], []
    for name in sorted(used):
        m, files = used[name]
        dist = f"{m['name']}-{m['version']}-{m['build']}"
        pkg = os.path.join(fsldir, "pkgs", dist)
        if name.startswith("fsl-"):
            url, rev = git_source(os.path.join(pkg, "info", "recipe", "meta.yaml"))
            proj = url.rstrip("/").removesuffix(".git").rsplit("/", 1)[1]
            fname = f"{proj}-{rev}.tar.gz"
            archive = f"{url.removesuffix('.git')}/-/archive/{rev}/{fname}"
            cached = os.path.join(cache, fname)
            if not valid_tar(cached):
                print(f"    下载 {archive}")
                urllib.request.urlretrieve(archive, cached + ".part")
                os.replace(cached + ".part", cached)
                if not valid_tar(cached):
                    sys.exit(f"!! bad archive {archive}")
            if copy_source(cached, os.path.join(src_dir, fname)):
                trimmed.append(name)
            fsl_rows.append((name, m["version"], f"fsl-source/{fname}", f"{url.removesuffix('.git')} (tag {rev})", files))
        else:
            dest = os.path.join(lic_dir, f"{name}-{m['version']}")
            lic_src = os.path.join(pkg, "info", "licenses")
            if not os.path.isdir(lic_src):
                sys.exit(f"!! no licence files for {dist}")
            shutil.copytree(lic_src, dest, dirs_exist_ok=True)
            up = UPSTREAM.get(name, "").format(v=m["version"])
            other_rows.append((name, m["version"], m.get("license", ""), up, m.get("url", ""), files))

    data_rows = [(n, by_name[n]["version"]) for n in FSL_DATA if n in by_name]
    write_index(os.path.join(out, "SOURCES.md"), fsl_rows, other_rows, data_rows, trimmed)
    print(f"==> FSL 源码 {len(fsl_rows)} 个，其他运行库许可证 {len(other_rows)} 个")


def git_source(meta):
    text = open(meta).read()
    url = re.search(r"git_url:\s*'?([^\s']+)", text)
    rev = re.search(r"git_rev:\s*'?([^\s']+?)'?\s*$", text, re.M)
    if url and rev:
        return url.group(1), rev.group(1)
    m = re.search(r'build\s+"(https://git\.fmrib\.ox\.ac\.uk/[^"]+)"\s+"([^"]+)"', text)
    if m:
        return m.group(1), m.group(2)
    sys.exit(f"!! no source location in {meta}")


def copy_source(src, dest):
    """Copy a source archive, leaving out precomputed test outputs (tests/benchmarks/).

    These are reference result files for the package's unit tests, not source code;
    in basisfield they are ~68 MB. Small ones are kept. Returns True if anything was left out."""
    with tarfile.open(src) as t:
        members = t.getmembers()
        keep = [m for m in members if BENCH not in m.name + "/"]
        dropped = sum(m.size for m in members) - sum(m.size for m in keep)
        if dropped < 1_000_000:   # only bother when the test data is large
            shutil.copy(src, dest)
            return False
        with tarfile.open(dest, "w:gz") as o:
            for m in keep:
                o.addfile(m, t.extractfile(m) if m.isfile() else None)
    return True


def valid_tar(path):
    try:
        with tarfile.open(path) as t:
            return len(t.getnames()) > 0
    except Exception:
        return False


def write_index(path, fsl_rows, other_rows, data_rows, trimmed):
    L = ["# Source code and licences of bundled components", "",
         "std2sub bundles a few command-line tools and libraries from FSL "
         "(FMRIB Software Library, University of Oxford) and some open-source runtime "
         "libraries they need. They are passed on free of charge, under FSL's licence "
         "(`LICENCE.FSL`, non-commercial use only), which binds everyone who receives "
         "this software. As that licence requires, the complete, unmodified source code "
         "of every bundled FSL part is included in `fsl-source/`.", "",
         "## FSL (source included)", "",
         "| Package | Version | Source in this folder | Upstream | Bundled files |",
         "|---|---|---|---|---|"]
    for n, v, f, up, files in fsl_rows:
        L.append(f"| {n} | {v} | `{f}` | {up} | {', '.join(files)} |")
    if trimmed:
        L += ["", f"Every source file is included. Only precomputed unit-test reference outputs "
              f"(`tests/benchmarks/`, data rather than code) were left out of: {', '.join(trimmed)}; "
              f"they are in the upstream repository at the same tag."]
    L += ["", "## FSL data", "",
          "Data from these FSL packages is included unmodified (MNI152 templates; the "
          "Harvard-Oxford atlases, re-saved as label images), under the same FSL licence.", ""]
    for n, v in data_rows:
        L.append(f"- {n} {v}")
    L += ["", "## Other runtime libraries", "",
          "Unmodified binaries from conda-forge. Their licence texts are in `third-party/`.", "",
          "| Package | Version | Licence | Source code | Binary |", "|---|---|---|---|---|"]
    for n, v, lic, up, url, files in other_rows:
        L.append(f"| {n} | {v} | {lic} | {up} | {url} |")
    L.append("")
    with open(path, "w") as fh:
        fh.write("\n".join(L))


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    main(*sys.argv[1:])
