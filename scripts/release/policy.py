"""Release gates for GitHub-hosted runners. Never receive a signing key here."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

REPO = "DerDeathraven/daymail"
FEED = f"https://github.com/{REPO}/releases/latest/download/appcast.xml"
TAG = re.compile(r"daymail-(preview|signed)-([1-9]\d*)-([1-9]\d*)", re.ASCII)
VERSION = re.compile(r"\d+\.\d+\.\d+", re.ASCII)
# Only these files may be fetched on protected runners. Review changes before
# updating the hashes and the workflow's pin for this script.
PINS = {
    "scripts/release/ci-sign-dmg.sh": "0a5717ead08c4b0f553103064869292304a8927f0e67675fc594cd3a62706053",
    "scripts/release/apple-bundle.py": "d67ae6792fbe4a50a2437a017a60a04d02e8e119d32498b9df5387bc0b8edc69",
    "scripts/release/node.entitlements": "db385595be36a98380dab19657e53468021903db632cdd14efdf793017ab21bd",
    "Daymail.entitlements": "88d632a2a217eccf42214c4f192e2fe7e8b5fdf3a82f3c92cb5e195b269d1532",
    "DaymailMailService.entitlements": "c479446ccc1537f8b64d0bc2c4a7b5a64f80753659d0cdf5450c2927df8eb29b",
    "scripts/release/seal.sh": "17d4d4f75f69624c8362756fb2c21e8771f98f551447c659a4138806e2e74051",
    "scripts/release/sign-feed.sh": "aef25638ca6bfba9e3087f6bb2874e2e021e6e60850a2717e2d9066d5b9f0e91",
    "scripts/release/verify-feed.mjs": "e40ee7dcc0c03098d67a03addc1e0963f80ef8220691fcec6b4048817bbecdb1",
    "scripts/release/fetch-sparkle.sh": "eb3eb4f52253423c91684616d547d304eedf7fa52c7860f268f8ef869918130b",
}
APPLE = ("scripts/release/ci-sign-dmg.sh", "scripts/release/apple-bundle.py",
         "scripts/release/node.entitlements", "Daymail.entitlements", "DaymailMailService.entitlements")
SPARKLE = ("scripts/release/seal.sh", "scripts/release/sign-feed.sh", "scripts/release/verify-feed.mjs",
           "scripts/release/fetch-sparkle.sh")


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def trusted_tools(job):
    """No app checkout on either signer or publisher. Never load tools from the artifact."""
    names = {"apple": APPLE, "sign": SPARKLE, "rehearse": SPARKLE, "publish": ("scripts/release/verify-feed.mjs",)}
    for name in names[job]:
        path = Path(__file__).resolve().parent / name
        path.parent.mkdir(parents=True, exist_ok=True)
        url = f"https://raw.githubusercontent.com/{REPO}/{os.environ['GITHUB_SHA']}/{name}"
        subprocess.run(["curl", "-qfsS", "--proto", "=https", "--retry", "3",
                        "--max-time", "40", "-o", str(path), url], check=True)
        require(digest(path) == PINS[name], "Release tool hash mismatch: " + name)


def check_tag(tag, channel, run, attempt, released):
    match = TAG.fullmatch(tag)
    require(match and match[1] == channel and int(match[2]) == run and int(match[3]) <= attempt,
            "Unexpected channel, run number or attempt")
    build = (run, int(match[3]))
    for name in released:
        old = TAG.fullmatch(name)
        if old:
            require(channel == "signed" or old[1] != "signed", "Cannot downgrade to a preview")
            require((int(old[2]), int(old[3])) < build, "A release already exists at or above this build")
    return f"{build[0]}.{build[1]}"


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{path}"]))


def marketing_version(text):
    versions = set(re.findall(r"MARKETING_VERSION = ([^;]+);", text))
    require(len(versions) == 1 and VERSION.fullmatch(next(iter(versions))), "Inconsistent marketing version")
    return versions.pop()


def gate():
    env = os.environ
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_REF"] == "refs/heads/main",
            "Release jobs require the canonical main branch")
    if env["GITHUB_JOB"] in ("apple", "sign", "publish"):
        require(env["GITHUB_EVENT_NAME"] == "workflow_dispatch" and env["GITHUB_ACTOR_ID"] == "55985926"
                and env["GITHUB_TRIGGERING_ACTOR"] == env["GITHUB_ACTOR"], "Owner dispatch required")
    require(api("commits/main")["sha"] == env["GITHUB_SHA"], "A newer commit is on main")
    tags = subprocess.check_output(["gh", "api", "--paginate", f"repos/{REPO}/releases?per_page=100",
                                    "--jq", ".[] | select(.draft == false) | .tag_name"], text=True).splitlines()
    run = int(env["GITHUB_RUN_NUMBER"])
    attempt = int(env["GITHUB_RUN_ATTEMPT"])
    channel = env["CHANNEL"]
    tag = env.get("RELEASE_TAG", f"daymail-{channel}-{run}-{attempt}")
    build = check_tag(tag, channel, run, attempt, tags)
    refs = api(f"git/matching-refs/tags/{tag}")
    require(all(ref["ref"] != "refs/tags/" + tag for ref in refs), "Tag already exists")
    if "RELEASE_TAG" in env:
        project = api("contents/Daymail.xcodeproj/project.pbxproj?ref=" + env["GITHUB_SHA"])
        version = marketing_version(base64.b64decode(project["content"]).decode())
        require(env["MARKETING_VERSION"] == version, "Unexpected marketing version")
        require(re.fullmatch(r"[a-f0-9]{64}", env["DMG_SHA"]), "Unexpected digest")
        require(env["BUILD_NUMBER"] == build, "Build number does not match the release tag")
    else:
        text = Path("Daymail.xcodeproj/project.pbxproj").read_text()
        version = marketing_version(text)
        with open(env["GITHUB_OUTPUT"], "a") as out:
            print(f"tag={tag}\nbuild={build}\nversion={version}", file=out)
    print("Release eligible", tag, env["GITHUB_SHA"])


def candidate(folder):
    image = folder / "Daymail.dmg"
    require(not folder.is_symlink() and list(folder.iterdir()) == [image], "Expected one DMG")
    require(not image.is_symlink() and image.is_file() and image.stat().st_nlink == 1 and
            0 < image.stat().st_size < 2**31, "Unexpected archive type or size")
    return digest(image)


def publish():
    """Only invoked after independent verification in a fresh publication job."""
    env = os.environ
    tag = env["RELEASE_TAG"]
    version = env["MARKETING_VERSION"]
    build = env["BUILD_NUMBER"]
    files = ("Daymail.dmg", "Daymail.dmg.sha256", "appcast.xml")
    expected = {name: "sha256:" + digest(Path("release") / name) for name in files}
    require(expected["Daymail.dmg"] == "sha256:" + env["DMG_SHA"], "Release candidate changed")
    gate()
    if env["CHANNEL"] == "signed":
        title = f"Daymail {version} build {build}"
        status = "Signed with Developer ID and notarized by Apple."
    else:
        title = f"Daymail {version} Preview {build} (unnotarized)"
        status = "Apple has not notarized this preview. macOS Gatekeeper may block opening it."
    notes = (f"{status} For Apple silicon Macs running macOS 26 or later.\n\n"
             "Preview 7 and earlier require a one-time [download](https://jlcd.de/daymail/download). "
             "On newer versions, use **Daymail → Check for Updates…**.\n\nBuilt from " + env["GITHUB_SHA"] + ".")
    # gh creates a draft, uploads the complete asset set and only then publishes.
    subprocess.run(["gh", "release", "create", tag, *files, "--repo", REPO,
                    "--target", env["GITHUB_SHA"], "--latest", "--title", title, "--notes", notes],
                   cwd="release", check=True)
    release = api(f"releases/tags/{tag}")
    ref = api(f"git/ref/tags/{tag}")["object"]
    require(release.get("immutable") and ref["type"] == "commit" and ref["sha"] == env["GITHUB_SHA"]
            and release["target_commitish"] == env["GITHUB_SHA"]
            and {a["name"]: a["digest"] for a in release["assets"]} == expected,
            "Published release metadata differs from the verified release")


def public_check():
    for url, name in [(FEED, "appcast.xml"), ("https://jlcd.de/daymail/download", "Daymail.dmg")]:
        for attempt in range(6):
            response = subprocess.run(["curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https",
                                       "--max-time", "120", "--max-filesize", str((Path("release") / name).stat().st_size),
                                       "-o", "download.check", url])
            if not response.returncode and digest(Path("download.check")) == digest(Path("release") / name):
                print("Verified public download", name)
                break
            if attempt < 5:
                time.sleep(30)
        else:
            raise SystemExit("Published file not yet visible at " + url)


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "prepare":
        trusted_tools(os.environ["GITHUB_JOB"])
    elif cmd == "gate":
        gate()
    elif cmd == "candidate":
        sha = candidate(Path(sys.argv[2]))
        if len(sys.argv) == 4:
            require(sha == sys.argv[3], "Release candidate digest changed")
        print(sha)
    elif cmd == "publish":
        publish()
    elif cmd == "public-check":
        public_check()
    else:
        raise SystemExit("Unknown policy operation")
