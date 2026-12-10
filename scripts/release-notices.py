#!/usr/bin/env python3
"""Install third-party notices in the staged macOS app before code signing."""
import argparse
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "Daymail.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
NOTICE = re.compile(r"(license|licence|notice|copying|acknowledgments)(\..*)?", re.I)

# The Swift packages identify their vendored revisions in hash.txt but omit the
# upstream license files. Both pinned revisions have identical LICENSE and
# third_party/fiat/LICENSE files. Recheck the copies when a revision changes.
BORINGSSL = {
    "swift-crypto": ("CCryptoBoringSSL", "0226f30467f540a3f62ef48d453f93927da199b6"),
    "swift-nio-ssl": ("CNIOBoringSSL", "8eb25be6fa18d475291122887a7bccd3762ff236"),
}


def notices(checkouts):
    packages = {p.name.lower(): p for p in checkouts.iterdir() if p.is_dir()}
    for pin in json.loads(LOCK.read_text())["pins"]:
        name = pin["identity"]
        repo = packages.get(name)
        if repo is None:
            raise ValueError(f"Missing checkout for {name}")
        revision = pin["state"]["revision"]
        head = subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], text=True).strip()
        if head != revision:
            raise ValueError(f"Checkout differs from the app lockfile for {name}")
        files = [p for p in repo.iterdir() if p.is_file() and NOTICE.fullmatch(p.name)]
        if not any(p.name.lower().startswith(("license", "licence", "copying")) for p in files):
            raise ValueError(f"Missing package license for {name}")
        for folder in ("Source", "Sources"):
            files.extend(p for p in (repo / folder).rglob("*") if NOTICE.fullmatch(p.name) and p.is_file())
        yield f"{name} @ {revision}", pin["location"]
        for file in sorted(files):
            yield f"{name}/{file.relative_to(repo)}", file.read_text()
        if name in BORINGSSL:
            module, expected = BORINGSSL[name]
            recorded = (repo / "Sources" / module / "hash.txt").read_text().strip().split()[-1]
            if recorded != expected:
                raise ValueError(f"Review BoringSSL notices for {name} revision {recorded}")
        if name == "swift-crypto":
            # XKCP includes Brian Gladman's binary redistribution terms in a header.
            file = repo / "Sources/CXKCP/FIPS202-opt64/brg_endian.h"
            yield "XKCP / brg_endian.h", file.read_text().split("*/", 1)[0].removeprefix("/*").strip()
    for title, file in [("BoringSSL", "BoringSSL.txt"), ("BoringSSL / fiat-crypto", "fiat-crypto.txt")]:
        yield title, (ROOT / "scripts/notices" / file).read_text()
    yield "Public Suffix List", (
        "Distributed in source form in the MailIntelligence resource bundle.\n"
        "Source: https://publicsuffix.org/list/public_suffix_list.dat\n"
        "Mozilla Public License, v. 2.0: https://mozilla.org/MPL/2.0/"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkouts", required=True, type=Path)
    parser.add_argument("--app", required=True, type=Path)
    args = parser.parse_args()
    dest = args.app / "Contents/Resources/ThirdPartyNotices.txt"
    content = "\n\n".join(f"{title}\n{'=' * len(title)}\n{body.rstrip()}" for title, body in notices(args.checkouts))
    dest.write_text(content + "\n", encoding="utf-8")
    print(f"Installed third-party notices in {dest.name}")


if __name__ == "__main__":
    main()
