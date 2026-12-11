"""Build a standalone all-in-one OpenWrt .ipk package using Python 3."""
import argparse
import gzip
import hashlib
import io
import math
import pathlib
import tarfile

ROOT = pathlib.Path(__file__).resolve().parent

CONTROL_TEMPLATE = """\
Package: {package}
Version: {version}-{release}
Depends: luci-compat
Section: net
Architecture: {arch}
Installed-Size: {installed_size}
Maintainer: O0W2E1N7
Description: MiniEAP-SYSU 802.1X campus network authentication daemon with LuCI web interface
"""

CONFFILES = "/etc/minieap-sysu.conf\n"

POSTINST = """\
#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
[ -f /etc/minieap-sysu.conf ] && chmod 600 /etc/minieap-sysu.conf
rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* /tmp/luci-modulecache/*
exit 0
"""

PRERM = """\
#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
if [ "$1" = "remove" ] && [ -x /etc/init.d/minieap-sysu ]; then
    /etc/init.d/minieap-sysu stop >/dev/null 2>&1 || true
    /etc/init.d/minieap-sysu disable >/dev/null 2>&1 || true
fi
exit 0
"""


def make_targz(entries):
    """Create a deterministic GNU tar.gz archive from [(arcname, data_or_None, mode)]."""
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", filename="", mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tar:
            for name, data, mode in entries:
                info = tarfile.TarInfo(name)
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                info.mtime = 0
                info.mode = mode
                if data is None:
                    info.type = tarfile.DIRTYPE
                    info.size = 0
                    tar.addfile(info)
                else:
                    info.type = tarfile.REGTYPE
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def collect_data_entries(binary_path):
    files = {
        "./usr/sbin/minieap-sysu": (binary_path.read_bytes(), 0o755),
        "./etc/init.d/minieap-sysu": (
            (ROOT / "runtime" / "minieap-sysu.init").read_bytes().replace(b"\r\n", b"\n"),
            0o755,
        ),
        "./etc/minieap-sysu.conf": (
            (ROOT / "runtime" / "minieap-sysu.conf.example").read_bytes().replace(b"\r\n", b"\n"),
            0o600,
        ),
    }
    root_dir = ROOT / "root"
    for path in sorted(p for p in root_dir.rglob("*") if p.is_file()):
        rel = "./" + path.relative_to(root_dir).as_posix()
        mode = 0o755 if rel == "./usr/libexec/minieap-sysu-run" else 0o644
        files[rel] = (path.read_bytes().replace(b"\r\n", b"\n"), mode)

    dirs = set()
    for rel in files:
        parts = rel.split("/")[1:-1]
        cur = "."
        for part in parts:
            cur = cur + "/" + part
            dirs.add(cur + "/")

    entries = [(d, None, 0o755) for d in sorted(dirs)]
    for rel in sorted(files):
        data, mode = files[rel]
        entries.append((rel, data, mode))
    return entries, files


def build_ipk(binary_path, arch, version, release, out_dir, package="minieap-sysu"):
    data_entries, file_map = collect_data_entries(binary_path)
    data_tgz = make_targz(data_entries)
    installed_bytes = sum(len(data) for data, _ in file_map.values())
    installed_kb = max(1, math.ceil(installed_bytes / 1024))

    control_text = CONTROL_TEMPLATE.format(
        package=package,
        version=version,
        release=release,
        arch=arch,
        installed_size=installed_kb,
    ).encode("utf-8")

    control_entries = [
        ("./control", control_text, 0o644),
        ("./conffiles", CONFFILES.encode("ascii"), 0o644),
        ("./postinst", POSTINST.encode("ascii"), 0o755),
        ("./prerm", PRERM.encode("ascii"), 0o755),
    ]
    control_tgz = make_targz(control_entries)
    debian_binary = b"2.0\n"

    ipk_bytes = make_targz([
        ("./debian-binary", debian_binary, 0o644),
        ("./data.tar.gz", data_tgz, 0o644),
        ("./control.tar.gz", control_tgz, 0o644),
    ])

    out_dir.mkdir(parents=True, exist_ok=True)
    ipk_name = f"{package}_{version}-{release}_{arch}.ipk"
    ipk_path = out_dir / ipk_name
    ipk_path.write_bytes(ipk_bytes)

    # Self-verify the archive structure and file contents.
    with tarfile.open(ipk_path, "r:gz") as outer:
        assert outer.extractfile("./debian-binary").read() == debian_binary
        raw_data = outer.extractfile("./data.tar.gz").read()
        raw_ctrl = outer.extractfile("./control.tar.gz").read()
    with tarfile.open(fileobj=io.BytesIO(raw_data), mode="r:gz") as inner_data:
        for rel, (expected, expected_mode) in file_map.items():
            member = inner_data.getmember(rel)
            assert member.mode == expected_mode, f"mode mismatch on {rel}"
            assert inner_data.extractfile(member).read() == expected
    with tarfile.open(fileobj=io.BytesIO(raw_ctrl), mode="r:gz") as inner_ctrl:
        assert inner_ctrl.extractfile("./conffiles").read() == CONFFILES.encode("ascii")
        assert inner_ctrl.getmember("./postinst").mode == 0o755
        assert inner_ctrl.getmember("./prerm").mode == 0o755

    digest = hashlib.sha256(ipk_bytes).hexdigest()
    (out_dir / (ipk_name + ".sha256")).write_text(
        f"{digest}  {ipk_name}\n", encoding="ascii"
    )
    return ipk_path, digest


def main():
    parser = argparse.ArgumentParser(description="Build standalone OpenWrt .ipk for minieap-sysu.")
    parser.add_argument("--binary", required=True, type=pathlib.Path, help="Path to compiled minieap binary")
    parser.add_argument("--arch", default="aarch64_cortex-a53", help="OpenWrt opkg architecture")
    parser.add_argument("--version", default="1.7.0", help="Package version")
    parser.add_argument("--release", default="1", help="Package release number")
    parser.add_argument("--out-dir", default=ROOT / "dist", type=pathlib.Path, help="Output directory")
    args = parser.parse_args()

    ipk_path, digest = build_ipk(
        binary_path=args.binary.resolve(),
        arch=args.arch,
        version=args.version,
        release=args.release,
        out_dir=args.out_dir.resolve(),
    )
    print(ipk_path)
    print("SHA256:", digest)


if __name__ == "__main__":
    main()
