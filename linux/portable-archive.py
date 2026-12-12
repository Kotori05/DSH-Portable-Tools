#!/usr/bin/env python3
"""Create and restore Linux DSH Portable offline installations."""

import argparse
import base64
import ctypes
import gzip
import hashlib
import io
import json
import os
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib
from contextlib import ExitStack, contextmanager
from pathlib import Path


FORMAT_VERSION = 1
METADATA = ".dsh-portable-linux-archive.json"
MARKER = "portable-tools/.dsh-portable-linux-managed"
MARKER_CONTENT = b"DSH portable Linux tooling layout 1\n"
NODE = "runtime/node/bin/node"
NODE_HEADER = "runtime/node/include/node/node_version.h"
TOOLS = {
    MARKER,
    "portable-tools/export-portable-manifest.cjs",
    "portable-tools/portable-locks.cjs",
    "portable-tools/portable-utf8.cjs",
    "portable-tools/portable-i18n.cjs",
    "portable-tools/linux/portable.sh",
    "portable-tools/linux/portable-common.sh",
    "portable-tools/linux/portable-install.sh",
    "portable-tools/linux/portable-manifest.cjs",
    "portable-tools/linux/portable-archive.py",
}
# Layout 1 archives made before the interactive menu remain restorable.
INTERACTIVE_TOOLS = {"portable-tools/linux/portable-menu.sh", "portable-tools/linux/portable-web.py"}
OPTIONAL_TOOLS = INTERACTIVE_TOOLS | {
    "portable-tools/portable-extensions.cjs",
    "portable-tools/portable-settings-archive.cjs",
}
FIXED_FILES = TOOLS | {METADATA, "package.json", "package-lock.json", NODE}
FIXED_DIRECTORIES = {"portable-tools", "portable-tools/linux", "runtime", "runtime/node", "node_modules"}
DSH = "@deepseek-ai/dsh"
CORE = (DSH, "pnpm")
ELF_MACHINE = {"x64": 62, "arm64": 183}
PROFILE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
PACKAGE_NAME = re.compile(r"(?:@[a-z0-9_][a-z0-9_.-]*/)?[a-z0-9_][a-z0-9_.-]*", re.I)
VERSION = re.compile(
    r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}"
    r"(?:-[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?(?:\+[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?"
)
PLUGIN_SPEC = re.compile(
    r"[a-z0-9.*~^<>=| +_-]+|github:[a-z0-9_.-]+/[a-z0-9_.-]+(?:#[a-z0-9_./-]+)?|"
    r"https://codeload\.github\.com/[a-z0-9_.-]+/[a-z0-9_.-]+/tar\.gz/[0-9a-f]{40}", re.I
)
PUBLIC_NPM = re.compile(r"https://registry\.npmjs\.org/(?:@[a-z0-9_.-]+/)?[a-z0-9_.-]+/-/[a-z0-9_.+-]+\.tgz", re.I)
PROFILE_FILES = {"package.json", "pnpm-workspace.yaml", "pnpm-lock.yaml"}
DEPENDENCY_FIELDS = ("dependencies", "optionalDependencies", "devDependencies")
PRIVATE_NAME = re.compile(
    r"\.(?:git|hg|svn|cache|ssh|aws|azure|gnupg|DS_Store|npmrc|netrc|yarnrc(?:\.yml)?|env(?:\..*)?|"
    r"credentials(?:\..*)?)|(?:npmrc|_netrc)|credentials(?:\.(?:ya?ml|json|toml|ini|conf|txt))?|"
    r"id_(?:rsa|dsa|ecdsa|ed25519)(?:\..*)?|.+\.(?:pem|key|pfx|p12|ppk|log)", re.I
)
PNPM_STATE = {".modules.yaml", ".pnpm-workspace-state-v1.json"}
CREDENTIAL_FILES = (".env", "data/.env", "data/.credentials.yaml")
CREDENTIAL_LOCKS = {".portable.lock", ".portable-web.lock"}
SETTINGS_FILES = ("data/cordis.patch.yml", "data/.cordis.patch.yml")
SETTINGS_HELPER = "portable-settings-archive.cjs"
EXTENSIONS_HELPER = "portable-extensions.cjs"
WINDOWS_DEVICE = re.compile(r"(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³])\s*(?:\.|$)", re.I)


class ArchiveError(Exception):
    pass


def linux_arch():
    machine = platform.machine()
    arch = {"x86_64": "x64", "aarch64": "arm64", "arm64": "arm64"}.get(machine)
    if platform.system() != "Linux" or arch is None:
        raise ArchiveError("Linux offline archives require x64 or arm64 Linux")
    try:
        glibc = os.confstr("CS_GNU_LIBC_VERSION")
    except (OSError, ValueError):
        glibc = None
    if not glibc:
        raise ArchiveError("The bundled Node runtime requires glibc")
    return arch


def path_parts(name):
    if "\\" in name or any(ord(char) < 32 or ord(char) == 127 for char in name):
        raise ArchiveError(f"Invalid archive path: {name!r}")
    return name.split("/")


def payload_tree(parts):
    if parts[:2] == ["runtime", "node"]:
        return parts[:2]
    if parts[:1] == ["node_modules"]:
        return parts[:1]
    if len(parts) >= 4 and parts[0:2] == ["data", "profiles"] and parts[3] == "node_modules":
        return parts[:4]
    return []


def allowed_payload(parts):
    tree = payload_tree(parts)
    remainder = parts[len(tree):]
    return bool(tree) and not any(
        part in PNPM_STATE or PRIVATE_NAME.fullmatch(part) for part in remainder
    ) and remainder[-2:] != [".pnpm", "lock.yaml"]


def expected_kind(name, parts, variant):
    if name in FIXED_FILES or name in OPTIONAL_TOOLS:
        return "file"
    if name in FIXED_DIRECTORIES:
        return "directory"
    if parts[0] == "data":
        if variant != "plugins" or parts[:2] not in (["data"], ["data", "profiles"]):
            return None
        if len(parts) <= 2:
            return "directory"
        if not PROFILE_NAME.fullmatch(parts[2]):
            return None
        if len(parts) == 3 or parts[3:] == ["node_modules"]:
            return "directory"
        if len(parts) == 4 and parts[3] in PROFILE_FILES:
            return "file"
    if allowed_payload(parts):
        return "payload"
    return None


def register(entries, member, variant):
    name = member.name
    parts = path_parts(name)
    if any(part in ("", ".", "..") for part in parts) or name in entries:
        raise ArchiveError(f"Invalid or duplicate archive entry: {name!r}")
    if member.sparse is not None or member.size < 0:
        raise ArchiveError(f"Unsupported archive entry: {name!r}")
    kind = expected_kind(name, parts, variant)
    regular = member.type in (tarfile.REGTYPE, tarfile.AREGTYPE)
    if (regular and kind not in ("file", "payload") or
            member.isdir() and kind not in ("directory", "payload") or
            member.issym() and kind != "payload" or
            not (regular or member.isdir() or member.issym()) or
            not regular and member.size):
        raise ArchiveError(f"Unexpected archive entry or file type: {name!r}")
    if len(parts) > 1:
        parent = entries.get(name.rsplit("/", 1)[0])
        if parent is None or not parent.isdir():
            raise ArchiveError(f"Archive parent must be a directory before entry: {name!r}")
    entries[name] = member


def validate_links(entries):
    resolved = {}
    active = set()

    def resolve_link(member):
        name = member.name
        if name in resolved:
            return resolved[name]
        if name in active or len(active) >= 40:
            raise ArchiveError(f"Cyclic or excessively nested symbolic link: {name!r}")
        active.add(name)
        parts = name.split("/")
        boundary = payload_tree(parts)
        current = parts[:-1]
        target = path_parts(member.linkname)
        if not target[0]:
            raise ArchiveError(f"Symbolic link requires a relative target: {name!r}")
        for index, part in enumerate(target):
            if part == "..":
                if len(current) <= len(boundary):
                    raise ArchiveError(f"Symbolic link leaves its dependency or runtime tree: {name!r}")
                current = current[:-1]
            elif part not in (".", ""):
                current = current + [part]
            item = entries.get("/".join(current))
            if item is None:
                raise ArchiveError(f"Symbolic link has a missing target: {name!r}")
            if item.issym():
                current = resolve_link(item)
                item = entries["/".join(current)]
            if index + 1 < len(target) and not item.isdir():
                raise ArchiveError(f"Symbolic link target traverses a non-directory: {name!r}")
        active.remove(name)
        resolved[name] = current
        return current

    for member in entries.values():
        if member.issym():
            resolve_link(member)


def validate_layout(entries, variant):
    missing = (FIXED_FILES | FIXED_DIRECTORIES) - entries.keys()
    if missing:
        raise ArchiveError(f"Missing required archive entry: {min(missing)}")
    profiles = [name for name in entries if name.startswith("data/profiles/") and name.count("/") == 2]
    if variant == "plugins" and not profiles:
        raise ArchiveError("No installed profile dependency trees found for --with-plugins")
    for profile in profiles:
        for name in ("package.json", "pnpm-workspace.yaml", "node_modules"):
            if f"{profile}/{name}" not in entries:
                raise ArchiveError(f"Incomplete profile in archive: {profile}")
    validate_links(entries)
    return profiles


def exact_version(value):
    return isinstance(value, str) and VERSION.fullmatch(value) is not None


def read_json(path):
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ArchiveError(f"Expected a JSON object in {path}")
    return value


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def check_install(root, arch):
    if (root / MARKER).read_bytes() != MARKER_CONTENT:
        raise ArchiveError("Unsupported Linux Portable installation marker")
    with (root / NODE).open("rb") as stream:
        header = stream.read(20)
    if (header[:7] != b"\x7fELF\x02\x01\x01" or len(header) != 20 or
            header[7] not in (0, 3) or int.from_bytes(header[18:20], "little") != ELF_MACHINE[arch]):
        raise ArchiveError(f"Bundled Node is incompatible with Linux {arch}")
    package = read_json(root / "package.json")
    locked = read_json(root / "package-lock.json").get("packages")
    declared = package.get("dependencies")
    if (not isinstance(declared, dict) or not isinstance(locked, dict) or
            not isinstance(locked.get(""), dict) or locked[""].get("dependencies") != declared):
        raise ArchiveError("Root npm manifests do not match")
    for name, item in locked.items():
        if not isinstance(item, dict):
            raise ArchiveError("Invalid npm lockfile package entry")
        if name and (item.get("link") or ("resolved" in item and
                     (not isinstance(item["resolved"], str) or not PUBLIC_NPM.fullmatch(item["resolved"])))):
            raise ArchiveError("The root npm lockfile contains a nonportable dependency source")
    versions = {}
    for name, executable in zip(CORE, ("dsh", "pnpm")):
        archive_package = f"node_modules/{name}"
        installed = read_json(root / archive_package / "package.json")
        lock_package = locked.get(archive_package)
        version = declared.get(name)
        if (not exact_version(version) or not isinstance(lock_package, dict) or
                lock_package.get("version") != version or installed.get("name") != name or
                installed.get("version") != version):
            raise ArchiveError(f"Root npm manifests and installed version do not match for {name}")
        command = root / "node_modules" / ".bin" / executable
        if not command.is_file() or not os.access(command, os.X_OK):
            raise ArchiveError(f"Missing executable npm command: {executable}")
        versions[executable] = version
    if not os.access(root / NODE, os.X_OK):
        raise ArchiveError("Bundled Node must be executable")
    return versions


def profile_manifest(source, name):
    clean = {"name": f"dsh-profile-{name}", "private": True}
    for field in DEPENDENCY_FIELDS:
        if field not in source:
            continue
        deps = source[field]
        if not isinstance(deps, dict) or any(
            not PACKAGE_NAME.fullmatch(key) or not isinstance(spec, str) or not PLUGIN_SPEC.fullmatch(spec)
            for key, spec in deps.items()
        ):
            raise ArchiveError(f"Nonportable dependency spec in profile {name!r}")
        clean[field] = deps
    dsh = source.get("dsh")
    settings = dsh.get("profile") if isinstance(dsh, dict) else None
    bundles = settings.get("bundles", []) if isinstance(settings, dict) else []
    if not isinstance(bundles, list) or any(not isinstance(bundle, str) or not PACKAGE_NAME.fullmatch(bundle) for bundle in bundles):
        raise ArchiveError(f"Invalid bundle list in profile {name!r}")
    clean["dsh"] = {"profile": {"bundles": bundles}}
    return clean


def profile_workspace(linker):
    return (f"packages:\n  - .\nnodeLinker: {linker}\nautoInstallPeers: false\n"
            "packageImportMethod: copy\nmanagePackageManagerVersions: false\n").encode("utf-8")


def source_path(root, name, want_directory=False, optional=False):
    """Check each explicitly selected source component without following links."""
    path = root
    parts = name.split("/")
    for index, part in enumerate(parts):
        path = path / part
        try:
            mode = path.lstat().st_mode
        except FileNotFoundError:
            if optional:
                return None
            raise
        expected = stat.S_ISDIR if want_directory or index < len(parts) - 1 else stat.S_ISREG
        if not expected(mode):
            raise ArchiveError(f"Unexpected source file type: {name!r}")
    return path


def relocate_pnpm_shim(path, modules):
    # pnpm's POSIX shims can put the source install path in NODE_PATH. Keep
    # their package lookup rules and anchor those entries at the shim folder.
    data = path.read_bytes()
    sources = {os.fsencode(modules) + b"/"}
    relative = os.fsencode(os.path.relpath(modules, path.parent)) + b"/"
    target = re.search(rb"(?m)^(# cmd-shim-target=)(/[^\r\n]+)", data)
    if target:
        # A deployment may have generated the shim before renaming its stage.
        suffix = b"/data/profiles/" + os.fsencode(modules.parent.name) + b"/node_modules/"
        prefix, marker, package_path = target[2].rpartition(suffix)
        if not marker:
            raise ArchiveError(f"Profile command points outside its dependency tree: {path.name!r}")
        sources.add(prefix + marker)
        data = data[:target.start(2)] + relative + package_path + data[target.end(2):]

    def replace_node_path(line):
        values = []
        for value in line[2].split(b":"):
            for source in sources:
                if value == source[:-1]:
                    value = b"${basedir}/" + relative[:-1]
                    break
                if value.startswith(source):
                    value = b"${basedir}/" + relative + value[len(source):]
                    break
            if target and value.startswith(b"/"):
                raise ArchiveError(f"Profile command has an external NODE_PATH: {path.name!r}")
            values.append(value)
        return line[1] + b":".join(values)

    return re.sub(rb'(?m)^([ \t]*export NODE_PATH=")([^"\r\n]*)', replace_node_path, data)


def run_local(root, args, *, optional=False):
    env = {key: value for key, value in os.environ.items() if key not in {"NODE_OPTIONS", "NODE_PATH"}}
    env.update(DSH_HOME=str(root / "data"), XDG_CONFIG_HOME=str(root / "config"))
    result = subprocess.run([str(root / NODE), *args], cwd=root, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=90, check=False)
    if result.returncode and not optional:
        raise ArchiveError(f"Installed runtime check failed: {' '.join(str(arg) for arg in args)}")
    return None if result.returncode else result.stdout


def write_archive(tar, root, arch, variant):
    entries = {}

    def add(member, stream=None):
        register(entries, member, variant)
        tar.addfile(member, stream)

    def add_bytes(name, data):
        member = tarfile.TarInfo(name)
        member.size = len(data)
        member.mode = 0o644
        add(member, io.BytesIO(data))

    def add_path(path, name, profile_modules=None):
        details = path.lstat()
        member = tarfile.TarInfo(name)
        member.mtime = int(details.st_mtime)
        if stat.S_ISDIR(details.st_mode):
            member.type = tarfile.DIRTYPE
            member.mode = 0o755
            add(member)
        elif stat.S_ISREG(details.st_mode):
            member.mode = 0o755 if details.st_mode & 0o111 else 0o644
            if profile_modules is not None and path.parent.name == ".bin":
                data = relocate_pnpm_shim(path, profile_modules)
                member.size = len(data)
                add(member, io.BytesIO(data))
            else:
                member.size = details.st_size
                with path.open("rb") as stream:
                    add(member, stream)
        elif stat.S_ISLNK(details.st_mode):
            member.type = tarfile.SYMTYPE
            member.linkname = os.readlink(path)
            add(member)
        else:
            raise ArchiveError(f"Unsupported source file type: {name!r}")

    def add_tree(path, name, profile_modules=None):
        add_path(path, name, profile_modules)
        if not entries[name].isdir():
            return
        for child in sorted(path.iterdir()):
            member_name = f"{name}/{child.name}"
            if profile_modules is not None and path.name == ".bin" and child.suffix.lower() in (".cmd", ".ps1"):
                continue
            if allowed_payload(member_name.split("/")):
                add_tree(child, member_name, profile_modules)

    for name in sorted(FIXED_DIRECTORIES):
        source_path(root, name, want_directory=True)
    tools = TOOLS | {name for name in OPTIONAL_TOOLS if source_path(root, name, optional=True) is not None}
    if tools.intersection(INTERACTIVE_TOOLS) and not INTERACTIVE_TOOLS <= tools:
        raise ArchiveError("The interactive Portable tools are incomplete")
    for name in ("package.json", "package-lock.json", NODE, *sorted(tools)):
        source_path(root, name)
    versions = check_install(root, arch)
    node_version = run_local(root, ["--version"]).decode("ascii").strip()
    if not node_version.startswith("v") or not exact_version(node_version[1:]):
        raise ArchiveError("Bundled Node did not report an exact version")
    dsh_cli = root / "node_modules/.bin/dsh"
    if root / "node_modules" not in dsh_cli.resolve(strict=True).parents:
        raise ArchiveError("Installed DSH command points outside node_modules")
    dsh_version = run_local(root, [dsh_cli, "--version"]).decode("utf-8").strip()
    if dsh_version != versions["dsh"]:
        raise ArchiveError("DSH CLI version differs from the installation manifests")
    metadata = dict(formatVersion=FORMAT_VERSION, platform="linux", arch=arch, variant=variant,
                    node=node_version[1:], nodeSha256=file_digest(root / NODE), **versions)
    add_bytes(METADATA, (json.dumps(metadata, sort_keys=True) + "\n").encode("utf-8"))
    for directory in ("portable-tools", "portable-tools/linux", "runtime"):
        add_path(root / directory, directory)
    for name in ("package.json", "package-lock.json", *sorted(tools)):
        add_path(root / name, name)
    for tree in ("runtime/node", "node_modules"):
        add_tree(root / tree, tree)

    if variant == "plugins":
        profiles = source_path(root, "data/profiles", want_directory=True, optional=True)
        if profiles is not None:
            add_path(root / "data", "data")
            add_path(profiles, "data/profiles")
            for profile in sorted(profiles.iterdir()):
                if profile.name.startswith(".") or not (profile.is_dir() or profile.is_symlink()):
                    continue
                if not PROFILE_NAME.fullmatch(profile.name):
                    raise ArchiveError(f"Unsupported profile name: {profile.name!r}")
                prefix = f"data/profiles/{profile.name}"
                manifest = source_path(root, f"{prefix}/package.json", optional=True)
                modules = source_path(root, f"{prefix}/node_modules", want_directory=True, optional=True)
                if manifest is None or modules is None:
                    continue
                settings = profile_manifest(read_json(manifest), profile.name)
                workspace = source_path(root, f"{prefix}/pnpm-workspace.yaml", optional=True)
                workspace_text = workspace.read_text(encoding="utf-8-sig") if workspace else ""
                linker = re.search(r"^nodeLinker:\s*['\"]?(hoisted|isolated)\b", workspace_text, re.M)
                add_path(profile, prefix)
                add_bytes(f"{prefix}/package.json", (json.dumps(settings, indent=2) + "\n").encode("utf-8"))
                add_bytes(f"{prefix}/pnpm-workspace.yaml", profile_workspace(linker[1] if linker else "isolated"))
                if source_path(root, f"{prefix}/pnpm-lock.yaml", optional=True):
                    lock = run_local(root, [root / "portable-tools/portable-locks.cjs", "export-profile", profile], optional=True)
                    if lock:
                        add_bytes(f"{prefix}/pnpm-lock.yaml", lock)
                    else:
                        print(f"Portable: omitting incompatible recovery lock for profile {profile.name!r}", file=sys.stderr)
                add_tree(modules, f"{prefix}/node_modules", modules)
    validate_layout(entries, variant)


def parse_metadata(tar, member, arch):
    if member.name != METADATA or member.type not in (tarfile.REGTYPE, tarfile.AREGTYPE) or not 0 < member.size <= 4096:
        raise ArchiveError("Missing Linux Portable archive metadata")
    with tar.extractfile(member) as stream:
        metadata = json.load(stream)
    if not isinstance(metadata, dict) or type(metadata.get("formatVersion")) is not int or metadata["formatVersion"] != FORMAT_VERSION:
        raise ArchiveError("Unsupported Linux Portable archive format version")
    if metadata.get("platform") != "linux" or metadata.get("arch") != arch:
        raise ArchiveError(f"Archive must target Linux {arch}")
    if (metadata.get("variant") not in ("clean", "plugins") or
            not all(exact_version(metadata.get(key)) for key in ("node", "dsh", "pnpm")) or
            not isinstance(metadata.get("nodeSha256"), str) or not re.fullmatch(r"[0-9a-f]{64}", metadata["nodeSha256"])):
        raise ArchiveError("Invalid Linux Portable archive metadata")
    return metadata


def extract_archive(archive, root, arch):
    entries = {}
    with gzip.open(archive, "rb") as compressed:
        with tarfile.open(fileobj=compressed, mode="r|") as tar:
            metadata_member = tar.next()
            if metadata_member is None:
                raise ArchiveError("Empty Linux Portable archive")
            metadata = parse_metadata(tar, metadata_member, arch)
            variant = metadata["variant"]
            # Iteration includes the first member already read with next().
            for member in tar:
                register(entries, member, variant)
                if member.name == METADATA or member.issym():
                    continue
                target = root / member.name
                if member.isdir():
                    target.mkdir()
                else:
                    with tar.extractfile(member) as source, target.open("xb") as output:
                        shutil.copyfileobj(source, output)
                    target.chmod(0o755 if member.mode & 0o111 else 0o644)
        # Finish the gzip stream so truncation and CRC errors are detected.
        tail = compressed.read(tarfile.RECORDSIZE + 1)
        if len(tail) > tarfile.RECORDSIZE or tail.strip(b"\0"):
            raise ArchiveError("Unexpected data after the Linux Portable tar payload")

    profiles = validate_layout(entries, variant)
    for member in entries.values():
        if member.issym():
            (root / member.name).symlink_to(member.linkname)
    versions = check_install(root, arch)
    if any(metadata[key] != version for key, version in versions.items()) or file_digest(root / NODE) != metadata["nodeSha256"]:
        raise ArchiveError("Archive versions or bundled Node checksum do not match its payload")
    if NODE_HEADER in entries:
        header = (root / NODE_HEADER).read_text(encoding="utf-8")
        components = [re.search(rf"^#define\s+NODE_{name}_VERSION\s+(\d+)", header, re.M) for name in ("MAJOR", "MINOR", "PATCH")]
        if not all(components) or ".".join(part[1] for part in components) != metadata["node"]:
            raise ArchiveError("Bundled Node version header differs from archive metadata")
    for profile in profiles:
        path = root / profile
        manifest = read_json(path / "package.json")
        if manifest != profile_manifest(manifest, path.name):
            raise ArchiveError(f"Unexpected profile manifest settings: {path.name!r}")
        if (path / "pnpm-workspace.yaml").read_bytes() not in (profile_workspace("isolated"), profile_workspace("hoisted")):
            raise ArchiveError(f"Unexpected pnpm workspace settings: {path.name!r}")
    for directory in ("data/profiles", "workspace", "config", "cache"):
        (root / directory).mkdir(parents=True, exist_ok=True)


def publish(source, target):
    # Ordinary POSIX rename can replace an existing empty directory.
    try:
        rename = ctypes.CDLL(None, use_errno=True).renameat2
    except AttributeError:
        raise ArchiveError("Publishing requires Linux renameat2 with no-replace support") from None
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    at_fdcwd = -100
    rename_noreplace = 1
    if rename(at_fdcwd, os.fsencode(source), at_fdcwd, os.fsencode(target), rename_noreplace):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), target)


def output_path(path):
    if not path.name or path.name == "..":
        raise ArchiveError(f"Invalid output path: {path}")
    target = path.parent.resolve(strict=True) / path.name
    if os.path.lexists(target):
        raise ArchiveError(f"Refusing to overwrite existing path: {target}")
    return target


def package(install_root, output, with_plugins):
    arch = linux_arch()
    root = install_root.resolve(strict=True)
    target = output_path(output)
    if not target.name.endswith(".tar.gz"):
        raise ArchiveError("Offline packages must use the .tar.gz extension")
    # The archive staging directory must not become part of the archive itself.
    for name in ("runtime/node", "node_modules", "data/profiles", "portable-tools"):
        tree = root / name
        if target.parent == tree or tree in target.parents:
            raise ArchiveError(f"Archive output cannot be inside {name}")
    with tempfile.TemporaryDirectory(prefix=".dsh-package-", dir=target.parent) as temporary:
        stage = Path(temporary) / "archive.tar.gz"
        with tarfile.open(stage, "w:gz", format=tarfile.PAX_FORMAT, compresslevel=6) as tar:
            write_archive(tar, root, arch, "plugins" if with_plugins else "clean")
        publish(stage, target)
    print(f"Portable archive created at {target}")


def credential_parts(name):
    parts = tuple(name.split("/"))
    for part in parts:
        if (not part or part.endswith((".", " ")) or WINDOWS_DEVICE.match(part) or
                any(ord(char) < 32 or ord(char) == 127 or char in '<>:"|?*\\' or
                    0xD800 <= ord(char) <= 0xDFFF for char in part)):
            raise ArchiveError(f"Invalid credential path: {name!r}")
    return parts


def settings_entry(parts):
    return ("/".join(parts) in SETTINGS_FILES or
            len(parts) == 4 and parts[:2] == ("data", "profiles") and
            PROFILE_NAME.fullmatch(parts[2]) and parts[3] == "cordis.patch.yml")


def allowed_credential(parts, directory):
    if parts[0] == "config":
        return ((directory or len(parts) > 1) and
                (len(parts) == 1 or parts[1].casefold() not in CREDENTIAL_LOCKS))
    if directory:
        return (parts in (("data",), ("data", "profiles")) or
                settings_entry((*parts, "cordis.patch.yml")))
    return "/".join(parts) in CREDENTIAL_FILES or settings_entry(parts)


def register_credential(layout, parts, directory):
    for count in range(1, len(parts) + 1):
        prefix = parts[:count]
        key = tuple(part.casefold() for part in prefix)
        item = (prefix, count < len(parts) or directory)
        if layout.setdefault(key, item) != item:
            raise ArchiveError(f"Conflicting credential path: {'/'.join(parts)!r}")


@contextmanager
def credential_directory(path, parent=None):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        yield descriptor
    finally:
        os.close(descriptor)


@contextmanager
def credential_parent(root, parts):
    with ExitStack() as stack:
        descriptor = root
        for part in parts:
            descriptor = stack.enter_context(credential_directory(part, descriptor))
        yield descriptor


@contextmanager
def credential_root(path):
    absolute = Path(os.path.abspath(path))
    with credential_directory(absolute.anchor) as anchor:
        with credential_parent(anchor, absolute.parts[1:]) as descriptor:
            yield absolute, descriptor


def credential_stat(parent, name):
    try:
        return os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return None


def linked_credential(details):
    return (stat.S_ISLNK(details.st_mode) or
            getattr(details, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def regular_credential(details):
    return stat.S_ISREG(details.st_mode) and not linked_credential(details) and details.st_nlink == 1


@contextmanager
def read_credential(parent, name):
    descriptor = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(descriptor, "rb") as stream:
        if not regular_credential(os.fstat(stream.fileno())):
            raise ArchiveError(f"Linked or special credential file: {name!r}")
        yield stream


def credential_sources(root):
    files = []
    settings = []
    layout = {}

    def add_file(parent, parts, output, details=None):
        if details is None:
            details = credential_stat(parent, parts[-1])
        if details is not None:
            name = "/".join(parts)
            credential_parts(name)
            if not regular_credential(details):
                raise ArchiveError(f"Linked or special credential file: {name!r}")
            register_credential(layout, parts, False)
            output.append(parts)

    def walk_config(parent, parts):
        for name in sorted(os.listdir(parent)):
            if len(parts) == 1 and name.casefold() in CREDENTIAL_LOCKS:
                continue
            path = (*parts, name)
            credential_parts("/".join(path))
            details = credential_stat(parent, name)
            if details is None:
                raise ArchiveError(f"Credential source disappeared: {'/'.join(path)!r}")
            if stat.S_ISDIR(details.st_mode) and not linked_credential(details):
                register_credential(layout, path, True)
                with credential_directory(name, parent) as directory:
                    walk_config(directory, path)
            else:
                add_file(parent, path, files, details)

    add_file(root, (".env",), files)
    if credential_stat(root, "config") is not None:
        with credential_directory("config", root) as directory:
            walk_config(directory, ("config",))
    if credential_stat(root, "data") is not None:
        with credential_directory("data", root) as data:
            for name in CREDENTIAL_FILES[1:]:
                add_file(data, tuple(name.split("/")), files)
            for name in SETTINGS_FILES:
                add_file(data, tuple(name.split("/")), settings)
            if credential_stat(data, "profiles") is not None:
                with credential_directory("profiles", data) as profiles:
                    for name in sorted(os.listdir(profiles)):
                        if not PROFILE_NAME.fullmatch(name):
                            continue
                        details = credential_stat(profiles, name)
                        if details is None:
                            continue
                        if linked_credential(details):
                            raise ArchiveError(f"Linked profile directory: {name!r}")
                        if stat.S_ISDIR(details.st_mode):
                            with credential_directory(name, profiles) as profile:
                                add_file(profile, ("data", "profiles", name, "cordis.patch.yml"), settings)
    return sorted(files), sorted(settings)


def local_portable_helper(name):
    tool_root = Path(__file__).resolve().parents[1]
    for candidate in (tool_root / name, tool_root / "root" / name):
        if candidate.is_file() and not candidate.is_symlink():
            return candidate
    return None


def settings_archive(root, mode, files):
    helper = local_portable_helper(SETTINGS_HELPER) or source_path(root, f"portable-tools/{SETTINGS_HELPER}", optional=True)
    if helper is None:
        raise ArchiveError("Portable settings parser is missing")
    source_path(root, NODE)
    result = run_local(root, [helper, mode, root, *files], optional=True)
    if result is None:
        raise ArchiveError("Could not process model or MCP settings")
    return result


def exported_settings(root, root_fd, settings, temporary):
    if not settings:
        return {}
    # The YAML helper reads verified snapshots while loading YAML from the installation.
    snapshots = {}
    for index, parts in enumerate(settings):
        snapshot = temporary / f"settings-{index}"
        with credential_parent(root_fd, parts[:-1]) as parent, read_credential(parent, parts[-1]) as source:
            with snapshot.open("xb") as output:
                shutil.copyfileobj(source, output)
        snapshots[os.path.relpath(snapshot, root)] = "/".join(parts)
    result = json.loads(settings_archive(root, "export", snapshots))
    if not isinstance(result, list):
        raise ArchiveError("Invalid Portable settings parser response")
    exported = {}
    for entry in result:
        if (not isinstance(entry, dict) or not isinstance(entry.get("relative"), str) or
                entry["relative"] not in snapshots or not isinstance(entry.get("encoded"), str)):
            raise ArchiveError("Invalid Portable settings parser response")
        name = snapshots.pop(entry["relative"])
        exported[name] = base64.b64decode(entry["encoded"], validate=True)
    return exported


def credentials(install_root, output):
    if not output.name.lower().endswith(".zip"):
        raise ArchiveError("Credential packages must use the .zip extension")
    with credential_root(install_root) as (root, root_fd), credential_root(output.parent) as (parent, _):
        target = output_path(parent / output.name)
        config = root / "config"
        if config in target.parents:
            raise ArchiveError("Credential ZIP output cannot be inside config")
        files, settings = credential_sources(root_fd)
        with tempfile.TemporaryDirectory(prefix=".dsh-credentials-", dir=parent) as directory:
            temporary = Path(directory)
            exported = exported_settings(root, root_fd, settings, temporary)
            if not files and not exported:
                raise ArchiveError("No credential files or model or MCP settings found")
            stage = temporary / "credentials.zip"
            with zipfile.ZipFile(stage, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as private:
                stage.chmod(0o600)
                for parts in files:
                    entry = zipfile.ZipInfo("/".join(parts))
                    entry.external_attr = (stat.S_IFREG | 0o600) << 16
                    entry.compress_type = zipfile.ZIP_DEFLATED
                    with credential_parent(root_fd, parts[:-1]) as parent_fd:
                        with read_credential(parent_fd, parts[-1]) as source:
                            entry.file_size = os.fstat(source.fileno()).st_size
                            with private.open(entry, "w") as destination:
                                shutil.copyfileobj(source, destination)
                for name, data in exported.items():
                    entry = zipfile.ZipInfo(name)
                    entry.external_attr = (stat.S_IFREG | 0o600) << 16
                    private.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
            publish(stage, target)
    for parts in files:
        print("/".join(parts))
    for name in exported:
        print(name)
    print(f"Portable credential ZIP created at {target}")


def credential_zip_entries(private):
    layout = {}
    entries = {}
    for entry in private.infolist():
        # .NET ZIP tooling on Windows can store backslash separators.
        name = entry.orig_filename.replace("\\", "/")
        directory = name.endswith("/")
        parts = credential_parts(name[:-1] if directory else name)
        mode = entry.external_attr >> 16
        dos_attributes = entry.external_attr & 0xFFFF
        if (stat.S_IFMT(mode) not in (0, stat.S_IFDIR if directory else stat.S_IFREG) or
                mode & (stat.S_ISUID | stat.S_ISGID | stat.S_ISVTX) or dos_attributes & (0x400 | 0x08) or
                dos_attributes & 0x10 and not directory or directory and entry.file_size or
                entry.flag_bits & ~0x80E or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)):
            raise ArchiveError(f"Unsafe credential ZIP entry: {name!r}")
        if not allowed_credential(parts, directory):
            raise ArchiveError(f"Unexpected credential ZIP entry: {name!r}")
        if parts in entries:
            raise ArchiveError(f"Duplicate credential ZIP entry: {name!r}")
        register_credential(layout, parts, directory)
        entries[parts] = entry
    return layout.values(), entries


def restore_credentials(archive, staged_install_root):
    with credential_root(staged_install_root) as (root, root_fd), credential_root(archive.parent) as (_, archive_fd):
        with read_credential(archive_fd, archive.name) as source, zipfile.ZipFile(source) as private:
            layout, entries = credential_zip_entries(private)
            created = []
            settings = []
            children = {}
            try:
                for parts, directory in layout:
                    prefix, name = parts[:-1], parts[-1]
                    with credential_parent(root_fd, prefix) as parent:
                        if prefix not in children:
                            children[prefix] = {}
                            for child in os.listdir(parent):
                                children[prefix].setdefault(child.casefold(), []).append(child)
                        matches = children[prefix].get(name.casefold())
                        if matches and matches != [name]:
                            raise ArchiveError(f"Conflicting destination credential path: {'/'.join(parts)!r}")
                        if directory:
                            details = credential_stat(parent, name)
                            if details is None:
                                os.mkdir(name, 0o700, dir_fd=parent)
                                created.append((parts, True))
                            elif not stat.S_ISDIR(details.st_mode) or linked_credential(details):
                                raise ArchiveError(f"Invalid destination credential directory: {'/'.join(parts)!r}")
                            if parts in entries:
                                # Opening checks local ZIP metadata even for an empty directory entry.
                                with private.open(entries[parts]) as member:
                                    member.read(1)
                        else:
                            descriptor = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                                                 0o600, dir_fd=parent)
                            created.append((parts, False))
                            with os.fdopen(descriptor, "wb") as output, private.open(entries[parts]) as member:
                                os.fchmod(output.fileno(), 0o600)
                                shutil.copyfileobj(member, output)
                            if settings_entry(parts):
                                settings.append("/".join(parts))
                if settings:
                    statuses = settings_archive(root, "prepare-restore", settings).splitlines()
                    if b"legacy-openalex-disabled" in statuses:
                        print("Portable: Disabled restored legacy OpenAlex settings because its server or guide is missing.",
                              file=sys.stderr)
                    if b"portable-extensions-disabled" in statuses:
                        print("Portable: Disabled restored local extension settings because required files are missing.",
                              file=sys.stderr)
            except (Exception, KeyboardInterrupt):
                for parts, directory in reversed(created):
                    with credential_parent(root_fd, parts[:-1]) as parent:
                        remove = os.rmdir if directory else os.unlink
                        remove(parts[-1], dir_fd=parent)
                raise


def retain_restore_helpers(stage):
    for name in (SETTINGS_HELPER, EXTENSIONS_HELPER):
        source = local_portable_helper(name)
        target = stage / "portable-tools" / name
        if source is not None and not target.exists():
            with source.open("rb") as original, target.open("xb") as output:
                shutil.copyfileobj(original, output)


def restore_extensions(stage, manifest):
    helper = local_portable_helper(EXTENSIONS_HELPER) or source_path(stage, f"portable-tools/{EXTENSIONS_HELPER}", optional=True)
    if helper is None:
        raise ArchiveError("Portable extension installer is missing")
    env = {key: value for key, value in os.environ.items() if key not in {"NODE_OPTIONS", "NODE_PATH"}}
    result = subprocess.run([stage / NODE, helper, "install", stage, manifest.absolute()], cwd=stage, env=env, check=False)
    if result.returncode not in (0, 2):
        raise ArchiveError("Portable extension installation failed")


def restore(archive, destination, credentials_archive=None, extensions_manifest=None):
    arch = linux_arch()
    target = output_path(destination)
    with tempfile.TemporaryDirectory(prefix=".dsh-restore-", dir=target.parent) as temporary:
        stage = Path(temporary) / "installation"
        stage.mkdir()
        extract_archive(archive, stage, arch)
        retain_restore_helpers(stage)
        if extensions_manifest is not None:
            restore_extensions(stage, extensions_manifest)
        if credentials_archive is not None:
            restore_credentials(credentials_archive, stage)
        publish(stage, target)
    print(f"Portable installation restored to {target}")


def interrupted(_signum, _frame):
    raise InterruptedError("Archive operation interrupted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    package_parser = commands.add_parser("package", help="package an installed Linux Portable tree")
    package_parser.add_argument("--with-plugins", action="store_true")
    package_parser.add_argument("install_root", type=Path)
    package_parser.add_argument("output", type=Path)
    credentials_parser = commands.add_parser("credentials", help="export private credentials and model/MCP settings")
    credentials_parser.add_argument("install_root", type=Path)
    credentials_parser.add_argument("output", type=Path)
    restore_parser = commands.add_parser("restore", help="restore into a new installation directory")
    restore_parser.add_argument("archive", type=Path)
    restore_parser.add_argument("destination", type=Path)
    restore_parser.add_argument("--credentials", type=Path)
    restore_parser.add_argument("--extensions", type=Path)
    staged_parser = commands.add_parser("restore-credentials", help="restore a private ZIP into a staged installation")
    staged_parser.add_argument("archive", type=Path)
    staged_parser.add_argument("staged_install_root", type=Path)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, interrupted)
    try:
        if args.command == "package":
            package(args.install_root, args.output, args.with_plugins)
        elif args.command == "credentials":
            credentials(args.install_root, args.output)
        elif args.command == "restore-credentials":
            restore_credentials(args.archive, args.staged_install_root)
        else:
            restore(args.archive, args.destination, args.credentials, args.extensions)
    except (ArchiveError, OSError, ValueError, EOFError, RuntimeError, tarfile.TarError, zipfile.BadZipFile,
            zlib.error, subprocess.SubprocessError) as exc:
        print(f"Portable: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
