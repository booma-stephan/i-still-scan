#!/usr/bin/env python3
"""Install the provisioned Indra runtime into a macOS app and sign its native code."""

import importlib.metadata
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

from indra_ocr.models import HF_REVISION, model_dir


MODEL_REVISION = "a04fa100e778192aa54d040a983983c6d3ee4ce5"


def output(*args):
    return subprocess.check_output(args, text=True)


def bundle(app, signing_flags):
    distribution = importlib.metadata.distribution("indra-ocr")
    if distribution.version != "1.2.0" or HF_REVISION != "v1.2.0":
        raise SystemExit("Install Indra OCR 1.2.0 with scripts/setup-ocr.sh before packaging.")

    contents = app / "Contents" / "Helpers" / "IndraOCR.app" / "Contents"
    resources = contents / "Resources"
    python_lib = resources / "Python" / "lib"
    frameworks = contents / "Frameworks"
    executable_dir = contents / "MacOS"
    executable_dir.mkdir(parents=True)

    base = Path(sys.base_prefix)
    if not (base / "lib" / "libpython3.13.dylib").is_file():
        raise SystemExit("Package Indra with the managed Python runtime installed by uv.")
    ignore_cache = shutil.ignore_patterns("__pycache__", "*.pyc")
    shutil.copytree(base / "lib", python_lib, ignore=ignore_cache)
    shutil.copytree(
        Path(sys.prefix) / "lib" / "python3.13" / "site-packages",
        python_lib / "python3.13" / "site-packages",
        dirs_exist_ok=True, ignore=ignore_cache,
    )
    (contents / "lib").symlink_to("Resources/Python/lib", target_is_directory=True)
    python = executable_dir / "python3.13"
    shutil.copy2(Path(sys.executable).resolve(), python)

    models = model_dir(revision=MODEL_REVISION, math=False)
    if models.name != MODEL_REVISION:
        raise SystemExit("Unexpected Indra model snapshot")
    shutil.copytree(models, resources / "Models")
    for source, target in (
        ("LICENSE", "Indra-Code-License.txt"),
        ("MODEL_LICENSE", "Indra-Model-License.txt"),
    ):
        license_file = next(file for file in distribution.files if file.name == source and "licenses" in file.parts)
        shutil.copyfile(distribution.locate_file(license_file), resources / target)

    # Keep Python’s resource layout through relative symlinks. Native code lives in
    # Frameworks, where the enclosing signature can verify each item as code.
    code = {}
    for source in sorted(python_lib.rglob("*")):
        if source.suffix in {".dylib", ".so"} and source.is_file() and not source.is_symlink():
            path = source.relative_to(python_lib)
            directories = [part.replace(".", "_") for part in path.parts[:-1]]
            code[source] = frameworks.joinpath(*directories, source.name)

    for source, target in code.items():
        target.parent.mkdir(parents=True, exist_ok=True)
        source.rename(target)
        source.symlink_to(os.path.relpath(target, source.parent))

    for source, target in code.items():
        changes = []
        for line in output("otool", "-L", str(target)).splitlines():
            dependency = line.strip().split(" (compatibility ", 1)[0]
            if not dependency.startswith("@loader_path/"):
                continue
            original = Path(os.path.normpath(source.parent / dependency.removeprefix("@loader_path/")))
            if original in code:
                replacement = "@loader_path/" + os.path.relpath(code[original], target.parent)
                if replacement != dependency:
                    changes += ["-change", dependency, replacement]
        if changes:
            subprocess.run(["install_name_tool", *changes, str(target)], check=True)
        subprocess.run(["codesign", *signing_flags, str(target)], check=True)

    minimum = (14, 0)
    for binary in [python, *code.values()]:
        for value in re.findall(r"^\s*minos\s+(\d+(?:\.\d+)*)", output("vtool", "-show-build", str(binary)), re.M):
            minimum = max(minimum, tuple(map(int, value.split("."))))
    minimum_version = ".".join(map(str, minimum))
    with (contents / "Info.plist").open("wb") as file:
        plistlib.dump({
            "CFBundleExecutable": python.name,
            "CFBundleIdentifier": "local.scandesk.app.indra",
            "CFBundleName": "Indra OCR",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": distribution.version,
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": minimum_version,
        }, file)
    subprocess.run(["codesign", *signing_flags, str(contents.parent)], check=True)
    with (app / "Contents" / "Info.plist").open("rb") as file:
        metadata = plistlib.load(file)
    metadata["LSMinimumSystemVersion"] = minimum_version
    with (app / "Contents" / "Info.plist").open("wb") as file:
        plistlib.dump(metadata, file)
    print(f"Bundled Indra {distribution.version} (macOS {minimum_version}+)", file=sys.stderr)


if __name__ == "__main__":
    bundle(Path(sys.argv[1]).resolve(), sys.argv[2:])
