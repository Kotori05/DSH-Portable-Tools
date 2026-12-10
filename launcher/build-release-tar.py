#!/usr/bin/env python3
"""Build the Linux-only DSH Portable Tools release archive."""

import argparse
import os
from pathlib import Path
import re
import tarfile
import tempfile


LAUNCHER = Path(__file__).resolve().parent
REPOSITORY = LAUNCHER.parent


def linux_payload(root, linux_root):
    paths = (LAUNCHER / "linux-release-files.txt").read_text(encoding="utf-8")
    for relative in paths.splitlines():
        directory, _, name = relative.rpartition("/")
        source = (linux_root if directory else root) / name
        if source.parent.is_symlink() or source.is_symlink() or not source.is_file():
            raise ValueError(f"Expected a regular payload file: {source}")
        yield relative, source


def build_release(root, linux_root, output, folder):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 _.-]*", folder) or folder.endswith((".", " ")):
        raise ValueError("Invalid folder name.")
    if os.path.lexists(output):
        raise FileExistsError(f"Release already exists. Choose a new --output-path: {output}")
    payload = list(linux_payload(root, linux_root))
    output.parent.mkdir(parents=True, exist_ok=True)
    tools = f"{folder}/portable-tools"

    with tempfile.TemporaryDirectory(prefix=".dsh-release-", dir=output.parent) as staging:
        temporary_archive = Path(staging) / output.name
        with tarfile.open(temporary_archive, "w:gz") as archive:
            for name in (folder, tools, f"{tools}/linux"):
                entry = tarfile.TarInfo(name)
                entry.type = tarfile.DIRTYPE
                entry.mode = 0o755
                archive.addfile(entry)
            for relative, source in payload:
                with source.open("rb") as payload_file:
                    entry = tarfile.TarInfo(f"{tools}/{relative}")
                    entry.size = os.fstat(payload_file.fileno()).st_size
                    entry.mode = 0o755 if relative.endswith(".sh") else 0o644
                    archive.addfile(entry, payload_file)
        # Publish a complete archive without overwriting a concurrent build's output.
        os.link(temporary_archive, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=REPOSITORY / "root")
    parser.add_argument("--linux-root", type=Path, default=REPOSITORY / "linux")
    parser.add_argument("--output-path", type=Path,
                        default=REPOSITORY / "dist" / "DSH-Portable-Tools-linux.tar.gz")
    parser.add_argument("--folder-name", default="DeepSeekHarness")
    args = parser.parse_args()
    output = args.output_path.absolute()
    try:
        build_release(args.root, args.linux_root, output, args.folder_name)
    except (OSError, ValueError, tarfile.TarError) as error:
        parser.exit(1, f"{error}\n")
    print(output)


if __name__ == "__main__":
    main()
