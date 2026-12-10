"""Run with python3 tests/portable-archive.test.py on x64 or arm64 Linux."""

import importlib.util
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "linux" / "portable-archive.py"
SPEC = importlib.util.spec_from_file_location("portable_archive", SCRIPT)
archive = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(archive)


def write(root, name, content, executable=False):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content.encode("utf-8") if isinstance(content, str) else content)
    if executable:
        path.chmod(0o755)
    return path


def write_json(root, name, content):
    return write(root, name, json.dumps(content) + "\n")


def make_install(root, arch):
    dependencies = {archive.DSH: "0.2.2-rc.5", "pnpm": "11.7.0"}
    locked = {"": {"dependencies": dependencies}}
    for name, version in dependencies.items():
        executable = name.rsplit("/", 1)[-1]
        directory = f"node_modules/{name}"
        locked[directory] = {"version": version}
        write_json(root, f"{directory}/package.json", {"name": name, "version": version})
        write(root, f"{directory}/bin.js", "#!/usr/bin/env node\n", executable=True)
        (root / "node_modules/.bin").mkdir(exist_ok=True)
        (root / "node_modules/.bin" / executable).symlink_to(f"../{name}/bin.js")
    write_json(root, "package.json", {"private": True, "dependencies": dependencies})
    write_json(root, "package-lock.json", {"packages": locked})
    elf_header = b"\x7fELF\x02\x01\x01" + b"\0" * 11 + archive.ELF_MACHINE[arch].to_bytes(2, "little")
    write(root, archive.NODE, elf_header, executable=True)
    write(root, archive.NODE_HEADER, "#define NODE_MAJOR_VERSION 24\n#define NODE_MINOR_VERSION 12\n#define NODE_PATCH_VERSION 0\n")
    write(root, "runtime/node/lib/npm-cli.js", "npm entry\n", executable=True)
    (root / "runtime/node/bin/npm").symlink_to("../lib/npm-cli.js")
    for tool in archive.TOOLS:
        write(root, tool, archive.MARKER_CONTENT if tool == archive.MARKER else "placeholder\n")
    write(root, "portable-tools/portable.cmd", "windows launcher\n")
    write(root, "config/npmrc", "registry token\n")
    write(root, "data/.env", "secret\n")
    write(root, "workspace/private.md", "private document\n")
    write(root, "logs/runtime.log", "logs\n")
    write(root, "cache/registry-cache", "registry cache\n")
    write(root, "node_modules/.npmrc", "node modules token\n")

    profile = "data/profiles/web"
    modules = root / profile / "node_modules"
    write_json(root, f"{profile}/package.json", {
        "dependencies": {"bundle": "1.2.3"},
        "dsh": {"profile": {"bundles": ["bundle"], "token": "secret"}},
        "config": {"token": "secret"},
        "scripts": {"install": "would-run"},
    })
    write(root, f"{profile}/pnpm-workspace.yaml", "nodeLinker: isolated\nregistry: private-registry\n")
    write(root, f"{profile}/pnpm-lock.yaml", "lockfileVersion: '9.0'\n")
    write(root, f"{profile}/cordis.patch.yml", "user patch\n")
    write(root, f"{profile}/node_modules/.modules.yaml", f"storeDir: {root}/cache/pnpm-store\n")
    write(root, f"{profile}/node_modules/.pnpm/lock.yaml", "local pnpm graph\n")
    package_path = ".pnpm/bundle@1.2.3/node_modules/bundle"
    write_json(modules, f"{package_path}/package.json", {"name": "bundle", "version": "1.2.3"})
    write(modules, f"{package_path}/index.js", "bundle entry\n")
    stage_modules = f"/old stage/{profile}/node_modules"
    write(modules, ".bin/example", (
        '#!/bin/sh\nbasedir=$(dirname "$0")\n'
        f'export NODE_PATH="{stage_modules}/.pnpm/node_modules:{modules}"\n'
        f'# cmd-shim-target={stage_modules}/{package_path}/index.js\n'
    ), executable=True)
    write(modules, ".bin/example.cmd", "windows shim\n")
    (modules / "bundle").symlink_to(package_path)


def local_command(_root, args, **_kwargs):
    if args == ["--version"]:
        return b"v24.12.0\n"
    if args[-1] == "--version":
        return b"0.2.2-rc.5\n"
    return b"lockfileVersion: '9.0'\n"


@unittest.skipUnless(sys.platform == "linux", "Linux ELF, symlinks and no-replace publication")
class PortableArchiveTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.workspace = Path(temporary.name)
        self.install = self.workspace / "source install"
        self.input_archive = self.workspace / "input.tar.gz"
        make_install(self.install, archive.linux_arch())

    def pack(self, plugins=False):
        with patch.object(archive, "run_local", side_effect=local_command):
            archive.package(self.install, self.input_archive, plugins)

    def restore_cli(self, source, destination):
        return subprocess.run([sys.executable, SCRIPT, "restore", source, destination], capture_output=True, text=True)

    def test_clean_round_trip_and_no_overwrite(self):
        self.pack()
        destination = self.workspace / "restored install"
        result = self.restore_cli(self.input_archive, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ("package.json", "package-lock.json", *archive.TOOLS):
            self.assertEqual((destination / name).read_bytes(), (self.install / name).read_bytes())
        self.assertEqual(os.readlink(destination / "runtime/node/bin/npm"), "../lib/npm-cli.js")
        self.assertEqual(os.readlink(destination / "node_modules/.bin/dsh"), "../@deepseek-ai/dsh/bin.js")
        self.assertTrue(os.access(destination / "node_modules/.bin/dsh", os.X_OK))
        for name in ("config", "data/profiles", "workspace", "cache"):
            self.assertEqual(list((destination / name).iterdir()), [])
        for name in ("data/.env", "logs", "node_modules/.npmrc", "portable-tools/portable.cmd"):
            self.assertFalse((destination / name).exists())
        self.assertIn("Refusing to overwrite", self.restore_cli(self.input_archive, destination).stderr)
        with self.assertRaisesRegex(archive.ArchiveError, "Refusing to overwrite"):
            self.pack()
        empty = self.workspace / "empty destination"
        empty.mkdir()
        with self.assertRaises(FileExistsError):
            archive.publish(destination, empty)
        self.assertEqual(list(empty.iterdir()), [])

    def test_plugins_round_trip_excludes_machine_settings(self):
        self.pack(plugins=True)
        destination = self.workspace / "restored plugins"
        result = self.restore_cli(self.input_archive, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        profile = destination / "data/profiles/web"
        manifest = json.loads((profile / "package.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["dependencies"], {"bundle": "1.2.3"})
        self.assertEqual(manifest["dsh"], {"profile": {"bundles": ["bundle"]}})
        self.assertNotIn("config", manifest)
        self.assertNotIn("scripts", manifest)
        self.assertEqual((profile / "pnpm-workspace.yaml").read_bytes(), archive.profile_workspace("isolated"))
        self.assertTrue((profile / "pnpm-lock.yaml").is_file())
        self.assertEqual((profile / "node_modules/bundle/index.js").read_text(), "bundle entry\n")
        shim = (profile / "node_modules/.bin/example").read_text()
        self.assertIn("${basedir}/../.pnpm/node_modules", shim)
        self.assertNotIn(str(self.install), shim)
        self.assertNotIn("/old stage/", shim)
        for name in ("cordis.patch.yml", "node_modules/.modules.yaml", "node_modules/.pnpm/lock.yaml", "node_modules/.bin/example.cmd"):
            self.assertFalse((profile / name).exists())

    def repack(self, label, *, metadata_changes=None, extra=()):
        bad = self.workspace / f"{label}.tar.gz"
        with tarfile.open(self.input_archive, "r:gz") as original, tarfile.open(bad, "w:gz") as result:
            for member in original:
                stream = original.extractfile(member) if member.isfile() else None
                if member.name == archive.METADATA and metadata_changes:
                    metadata = json.load(stream)
                    metadata.update(metadata_changes)
                    data = json.dumps(metadata).encode()
                    member.size = len(data)
                    stream = io.BytesIO(data)
                result.addfile(member, stream)
            for name, kind, target in extra:
                entry = tarfile.TarInfo(name)
                entry.type = kind
                entry.linkname = target
                result.addfile(entry)
        return bad

    def assert_rejected(self, source, diagnostic):
        destination = self.workspace / "rejected destination"
        result = self.restore_cli(source, destination)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(diagnostic, result.stderr)
        self.assertFalse(destination.exists())
        self.assertEqual(list(self.workspace.glob(".dsh-restore-*")), [])

    def test_malicious_paths_links_and_special_files(self):
        self.pack()
        link = tarfile.SYMTYPE
        cases = {
            "parent-traversal": ([("../outside", tarfile.REGTYPE, "")], "Invalid or duplicate"),
            "absolute-link": ([("runtime/node/bin/lib", link, "/etc")], "requires a relative target"),
            "cross-tree-link": ([("node_modules/outside", link, "../config")], "leaves its dependency or runtime tree"),
            "chained-escape": ([
                ("node_modules/deep", tarfile.DIRTYPE, ""),
                ("node_modules/deep/redirect", link, ".."),
                ("node_modules/escape", link, "deep/redirect/../package.json"),
            ], "leaves its dependency or runtime tree"),
            "cycle": ([("node_modules/cycle", link, "cycle")], "Cyclic"),
            "symlink-child": ([
                ("node_modules/alias", link, "."),
                ("node_modules/alias/child", tarfile.REGTYPE, ""),
            ], "Archive parent must be a directory"),
            "hardlink": ([("node_modules/hardlink", tarfile.LNKTYPE, "package.json")], "Unexpected archive entry"),
            "fifo": ([("node_modules/pipe", tarfile.FIFOTYPE, "")], "Unexpected archive entry"),
            "duplicate": ([("package.json", tarfile.REGTYPE, "")], "Invalid or duplicate"),
            "unexpected-config": ([("config", tarfile.DIRTYPE, "")], "Unexpected archive entry"),
        }
        for label, (extra, diagnostic) in cases.items():
            with self.subTest(label=label):
                self.assert_rejected(self.repack(label, extra=extra), diagnostic)

    def test_archive_metadata_platform_and_versions(self):
        self.pack()
        other_arch = "arm64" if archive.linux_arch() == "x64" else "x64"
        cases = {
            "windows": ({"platform": "win32"}, "Archive must target Linux"),
            "architecture": ({"arch": other_arch}, "Archive must target Linux"),
            "version": ({"formatVersion": 99}, "Unsupported Linux Portable archive format version"),
            "dsh-version": ({"dsh": "9.9.9"}, "versions or bundled Node checksum"),
            "node-version": ({"node": "9.9.9"}, "Bundled Node version header differs"),
            "node-checksum": ({"nodeSha256": "0" * 64}, "versions or bundled Node checksum"),
        }
        for label, (metadata, diagnostic) in cases.items():
            with self.subTest(label=label):
                self.assert_rejected(self.repack(label, metadata_changes=metadata), diagnostic)


if __name__ == "__main__":
    unittest.main()
