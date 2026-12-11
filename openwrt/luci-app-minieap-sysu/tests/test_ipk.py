"""Verify the standalone OpenWrt .ipk builder produces a valid opkg archive."""
import hashlib
import io
import pathlib
import subprocess
import sys
import tarfile
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import build_ipk  # noqa: E402

with tempfile.TemporaryDirectory(prefix="minieap-ipk-test-") as td:
    tmp = pathlib.Path(td)
    fake_bin = tmp / "minieap-sysu"
    fake_bin.write_bytes(b"\x7fELF" + b"\x00" * 128)
    out_dir = tmp / "dist"

    ipk_path, digest = build_ipk.build_ipk(
        binary_path=fake_bin,
        arch="aarch64_cortex-a53",
        version="1.7.0",
        release="1",
        out_dir=out_dir,
    )
    assert ipk_path.name == "minieap-sysu_1.7.0-1_aarch64_cortex-a53.ipk"
    sha_file = out_dir / (ipk_path.name + ".sha256")
    assert sha_file.read_text(encoding="ascii") == f"{digest}  {ipk_path.name}\n"
    assert hashlib.sha256(ipk_path.read_bytes()).hexdigest() == digest

    with tarfile.open(ipk_path, "r:gz") as outer:
        names = outer.getnames()
        assert names == ["./debian-binary", "./data.tar.gz", "./control.tar.gz"]
        assert outer.extractfile("./debian-binary").read() == b"2.0\n"
        ctrl_bytes = outer.extractfile("./control.tar.gz").read()
        data_bytes = outer.extractfile("./data.tar.gz").read()

    with tarfile.open(fileobj=io.BytesIO(ctrl_bytes), mode="r:gz") as ctrl:
        control = ctrl.extractfile("./control").read().decode("utf-8")
        assert "Package: minieap-sysu\n" in control
        assert "Version: 1.7.0-1\n" in control
        assert "Architecture: aarch64_cortex-a53\n" in control
        assert "Depends: luci-compat\n" in control
        assert ctrl.extractfile("./conffiles").read() == b"/etc/minieap-sysu.conf\n"
        for script_name in ("./postinst", "./prerm"):
            script = tmp / script_name.lstrip("./")
            script.write_bytes(ctrl.extractfile(script_name).read())
            subprocess.run(["/bin/sh", "-n", str(script)], check=True)

    with tarfile.open(fileobj=io.BytesIO(data_bytes), mode="r:gz") as data:
        expected_modes = {
            "./usr/sbin/minieap-sysu": 0o755,
            "./etc/init.d/minieap-sysu": 0o755,
            "./etc/minieap-sysu.conf": 0o600,
            "./usr/libexec/minieap-sysu-run": 0o755,
            "./usr/libexec/minieap-sysu-monitor.lua": 0o644,
            "./usr/lib/lua/luci/controller/minieap_sysu.lua": 0o644,
            "./usr/lib/lua/luci/model/minieap_sysu.lua": 0o644,
            "./usr/lib/lua/luci/model/minieap_session.lua": 0o644,
            "./usr/lib/lua/luci/view/minieap_sysu/index.htm": 0o644,
        }
        for path_name, mode in expected_modes.items():
            member = data.getmember(path_name)
            assert member.mode == mode, f"{path_name}: expected {oct(mode)}, got {oct(member.mode)}"
            assert member.uid == 0 and member.gid == 0
        assert data.extractfile("./usr/sbin/minieap-sysu").read() == fake_bin.read_bytes()

print("PASS: .ipk archive structure, GNU tar format, conffiles, modes, script syntax and sha256.")
