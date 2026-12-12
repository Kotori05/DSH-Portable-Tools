"""Run with python3 tests/portable-archive.test.py on x64 or arm64 Linux."""

import base64
import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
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

    def cli(self, *args):
        return subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, text=True)

    def restore_cli(self, source, destination, *options):
        return self.cli("restore", source, destination, *options)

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

    def test_private_zip_cli_round_trip(self):
        (self.install / "data/profiles/web/cordis.patch.yml").unlink()
        expected = {
            ".env": b"root-secret",
            "data/.env": b"secret\n",
            "data/.credentials.yaml": b"private-credentials",
            "config/npmrc": b"registry token\n",
            "config/nested/deep/token.bin": b"\x00\xffprivate",
            "config/nested/.portable-web.lock": b"ordinary nested file",
        }
        for name, data in expected.items():
            write(self.install, name, data, executable=True)
        for lock in archive.CREDENTIAL_LOCKS:
            (self.install / "config" / lock).symlink_to("missing")
        private = self.workspace / "private.zip"
        result = self.cli("credentials", self.install, private)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[:-1], sorted(expected))
        self.assertNotIn("root-secret", result.stdout + result.stderr)
        self.assertEqual(stat.S_IMODE(private.stat().st_mode), 0o600)
        with zipfile.ZipFile(private) as bundle:
            self.assertEqual(bundle.namelist(), sorted(expected))
            for name, data in expected.items():
                self.assertEqual(bundle.read(name), data)
        self.assertNotEqual(self.cli("credentials", self.install, private).returncode, 0)
        self.pack(plugins=True)
        with tarfile.open(self.input_archive) as public:
            self.assertTrue(set(expected).isdisjoint(public.getnames()))
            self.assertNotIn("config", public.getnames())
        destination = self.workspace / "restored installation"
        result = self.restore_cli(self.input_archive, destination, "--credentials", private)
        self.assertEqual(result.returncode, 0, result.stderr)
        for name, data in expected.items():
            path = destination / name
            self.assertEqual(path.read_bytes(), data)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE((destination / "config/nested").stat().st_mode), 0o700)
        for lock in archive.CREDENTIAL_LOCKS:
            self.assertFalse(os.path.lexists(destination / "config" / lock))
        self.assertNotEqual(self.cli("restore-credentials", private, destination).returncode, 0)
        self.assertEqual((destination / ".env").read_bytes(), expected[".env"])

    def test_windows_zip_in_online_stage_and_destination_collisions(self):
        bundle = self.workspace / "windows.zip"
        with zipfile.ZipFile(bundle, "w", compression=zipfile.ZIP_DEFLATED) as private:
            for name, value, attributes in ((".env", b"root", 0x20), ("config/", b"", 0x10),
                                            (r"config\nested\token.txt", b"token", 0x20),
                                            ("data/.env", b"data", 0x20)):
                entry = zipfile.ZipInfo(name)
                entry.create_system = 0
                entry.external_attr = attributes
                private.writestr(entry, value)
        destination = self.workspace / "online stage"
        destination.mkdir()
        existing = write(destination, "data/.env", b"existing")
        result = self.cli("restore-credentials", bundle, destination)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(existing.read_bytes(), b"existing")
        self.assertFalse((destination / ".env").exists())
        self.assertFalse((destination / "config").exists())
        existing.unlink()
        (destination / "Config").mkdir()
        result = self.cli("restore-credentials", bundle, destination)
        self.assertIn("Conflicting destination credential path", result.stderr)
        (destination / "Config").rmdir()
        (destination / "config").symlink_to(self.install / "config", target_is_directory=True)
        result = self.cli("restore-credentials", bundle, destination)
        self.assertIn("Invalid destination credential directory", result.stderr)
        self.assertFalse((self.install / "config/nested").exists())
        (destination / "config").unlink()
        result = self.cli("restore-credentials", bundle, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((destination / "config/nested/token.txt").read_bytes(), b"token")
        self.assertEqual((destination / "data/.env").read_bytes(), b"data")

    def test_export_rejects_linked_and_case_conflicting_sources(self):
        config = self.install / "config"
        bad = config / "bad"
        private = self.workspace / "private.zip"
        bad.symlink_to(self.install / "data/.env")
        result = self.cli("credentials", self.install, private)
        self.assertIn("Linked or special credential file", result.stderr)
        bad.unlink()
        os.link(self.install / "data/.env", bad)
        result = self.cli("credentials", self.install, private)
        self.assertIn("Linked or special credential file", result.stderr)
        bad.unlink()
        write(self.install, "config/A/first", b"first")
        write(self.install, "config/a/second", b"second")
        result = self.cli("credentials", self.install, private)
        self.assertIn("Conflicting credential path", result.stderr)
        self.assertFalse(private.exists())

    def test_corrupt_zip_never_publishes_the_offline_install(self):
        self.pack()
        private = self.workspace / "corrupt.zip"
        with zipfile.ZipFile(private, "w") as bundle:
            bundle.writestr(".env", b"zip-data-that-will-be-corrupted")
        raw = private.read_bytes().replace(b"zip-data-that-will-be-corrupted", b"bad-data-that-will-be-corrupted", 1)
        private.write_bytes(raw)
        destination = self.workspace / "rejected installation"
        result = self.restore_cli(self.input_archive, destination, "--credentials", private)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("CRC", result.stderr)
        self.assertFalse(destination.exists())
        self.assertEqual(list(self.workspace.glob(".dsh-restore-*")), [])

    def test_settings_export_and_prepare_restore_use_shared_helper(self):
        paths = ["data/cordis.patch.yml", "data/.cordis.patch.yml", "data/profiles/web/cordis.patch.yml"]
        for name in paths:
            write(self.install, name, b"source YAML\n")
        filtered = b'[{"id":"llm-deepseek","config":{"apiKey":"fixture"}}]\n'
        expected_modes = iter(("export", "prepare-restore", "prepare-restore"))

        def settings_command(root, args, *, optional=False):
            helper, mode, module_root, *files = args
            self.assertEqual(helper.name, archive.SETTINGS_HELPER)
            self.assertEqual(mode, next(expected_modes))
            self.assertEqual(root, module_root)
            self.assertTrue(optional)
            if mode == "export":
                entries = []
                for name in files:
                    self.assertEqual((root / name).read_bytes(), b"source YAML\n")
                    entries.append({"relative": name, "encoded": base64.b64encode(filtered).decode("ascii")})
                return json.dumps(entries).encode("ascii")
            self.assertCountEqual(files, paths)
            for name in files:
                self.assertEqual((root / name).read_bytes(), filtered)
            return None if root.name == "rejected settings" else b""

        private = self.workspace / "settings.zip"
        with patch.object(archive, "run_local", side_effect=settings_command):
            archive.credentials(self.install, private)
            with zipfile.ZipFile(private) as bundle:
                for name in paths:
                    self.assertEqual(bundle.read(name), filtered)
            for location in ("settings stage", "rejected settings"):
                stage = self.workspace / location
                write(stage, archive.NODE, b"unused Node fixture")
                if location == "settings stage":
                    archive.restore_credentials(private, stage)
                    self.assertEqual((stage / paths[-1]).read_bytes(), filtered)
                else:
                    with self.assertRaisesRegex(archive.ArchiveError, "Could not process model or MCP settings"):
                        archive.restore_credentials(private, stage)
                    self.assertEqual({path.name for path in stage.iterdir()}, {"runtime"})
        self.assertEqual(list(expected_modes), [])

    def test_offline_extensions_are_prepared_before_credentials(self):
        self.pack()
        private = self.workspace / "private.zip"
        manifest = self.workspace / "deployment.json"
        destination = self.workspace / "extended install"
        extension_file = "tools/openalex/dist/index.js"

        def install_extensions(stage, selected_manifest):
            self.assertEqual(selected_manifest, manifest)
            self.assertFalse(destination.exists())
            self.assertTrue((stage / "portable-tools" / archive.SETTINGS_HELPER).is_file())
            write(stage, extension_file, "extension installed\n")

        def apply_credentials(archive_path, stage):
            self.assertEqual(archive_path, private)
            self.assertTrue((stage / extension_file).is_file())
            write(stage, ".env", "credentials restored\n")

        with patch.object(archive, "restore_extensions", side_effect=install_extensions), \
                patch.object(archive, "restore_credentials", side_effect=apply_credentials):
            archive.restore(self.input_archive, destination, private, manifest)
        self.assertTrue((destination / extension_file).is_file())
        self.assertTrue((destination / ".env").is_file())


class CredentialZipValidationTest(unittest.TestCase):
    def test_rejects_unsafe_metadata_invalid_paths_and_collisions(self):
        regular = (stat.S_IFREG | 0o600) << 16
        cases = {
            "absolute": [("/config/key", regular)],
            "traversal": [(r"config\..\escape", regular)],
            "reserved device": [("config/COM1.key", regular)],
            "alternate stream": [("config/key:stream", regular)],
            "trailing period": [("config/key.", regular)],
            "outside policy": [("data/settings.json", regular)],
            "runtime lock": [("config/.portable-web.lock", regular)],
            "other runtime lock": [("config/.portable.lock", regular)],
            "archive link": [(".env", (stat.S_IFLNK | 0o777) << 16)],
            "FIFO": [(".env", stat.S_IFIFO << 16)],
            "reparse point": [(".env", 0x400)],
            "privileged mode": [(".env", (stat.S_IFREG | stat.S_ISUID | 0o600) << 16)],
            "directory carries data": [("config/", (stat.S_IFDIR | 0o700) << 16)],
            "normalized duplicate": [("config/key", regular), (r"config\key", regular)],
            "parent case conflict": [("config/A/key", regular), ("config/a/second", regular)],
            "file is parent": [("config/a", regular), ("config/a/child", regular)],
        }
        if os.sep == "\\":
            # ZipInfo normalizes host separators before writing the fixture.
            del cases["normalized duplicate"]
        for label, members in cases.items():
            with self.subTest(label=label):
                data = io.BytesIO()
                with zipfile.ZipFile(data, "w") as private:
                    for name, attributes in members:
                        entry = zipfile.ZipInfo(name)
                        entry.external_attr = attributes
                        private.writestr(entry, b"payload")
                with zipfile.ZipFile(data) as private, self.assertRaises(archive.ArchiveError):
                    archive.credential_zip_entries(private)


if __name__ == "__main__":
    unittest.main()
