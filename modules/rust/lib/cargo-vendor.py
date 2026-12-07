import json
import os
import shutil
import sys
import tomllib
from pathlib import Path


def crate_dir(checkout: Path, name: str) -> Path:
    found = []
    for manifest in checkout.rglob("Cargo.toml"):
        try:
            with manifest.open("rb") as file:
                package = tomllib.load(file).get("package", {})
        except tomllib.TOMLDecodeError:
            continue
        if package.get("name") == name:
            found.append(manifest.parent)
    if not found:
        sys.exit(f"no crate {name} in {checkout}")
    return min(found, key=lambda path: len(path.parts))


def main() -> None:
    vendored, spec, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    shutil.copytree(vendored, out, symlinks=True)
    os.chmod(out, 0o755)
    checkouts = out / ".git-checkouts"
    for package in json.loads(spec.read_text()):
        checkout = Path(package["checkout"])
        copy = checkouts / package["rev"]
        if not copy.exists():
            shutil.copytree(checkout, copy, symlinks=True)
            for directory, _, _ in os.walk(copy):
                os.chmod(directory, 0o755)
        relative = crate_dir(checkout, package["name"]).relative_to(checkout)
        entry = out / f"{package['name']}-{package['version']}"
        crate = copy / relative
        shutil.rmtree(crate)
        shutil.copytree(entry.resolve(), crate, symlinks=True)
        entry.unlink()
        entry.symlink_to(crate.relative_to(out))


main()
