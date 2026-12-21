"""Static checks shared by the isolated Apple signer and the DMG smoke test."""
import base64
import os
from pathlib import Path
import plistlib
import re
import stat
import sys


def require(condition, reason):
    if not condition:
        raise SystemExit("Invalid Daymail candidate: " + reason)


def verify_tree(app):
    # Sparkle's versioned framework links are the only links in the shipped app.
    # Require the literal destinations. No dependency-controlled paths are followed.
    framework = Path("Contents/Frameworks/Sparkle.framework")
    links = {framework / name: "Versions/Current/" + name for name in
             ("Autoupdate", "Resources", "Sparkle", "Updater.app", "XPCServices")}
    links[framework / "Versions/Current"] = "B"
    version = framework / "Versions/B"
    binaries = {
        Path("Contents/MacOS/Daymail"),
        Path("Contents/Library/LoginItems/DaymailMailService.app/Contents/MacOS/DaymailMailService"),
        Path("Contents/Resources/NewsletterBrowser/playwright/driver/node"),
        version / "Autoupdate", version / "Sparkle",
        version / "Updater.app/Contents/MacOS/Updater",
        version / "XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
        version / "XPCServices/Installer.xpc/Contents/MacOS/Installer",
    }
    require(not app.is_symlink() and app.is_dir(), "expected an app directory")
    pending = [app]
    while pending:
        for path in pending.pop().iterdir():
            rel = path.relative_to(app)
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode):
                require(links.pop(rel, None) == os.readlink(path), "unexpected symbolic link")
            elif stat.S_ISDIR(info.st_mode):
                pending.append(path)
            else:
                require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "unexpected file type or hard link")
                require(not info.st_mode & (stat.S_ISUID | stat.S_ISGID), "unexpected set-ID file")
                with path.open("rb") as stream:
                    magic = stream.read(4).hex()
                if magic in ("feedface", "cefaedfe", "feedfacf", "cffaedfe",
                             "cafebabe", "bebafeca", "cafebabf", "bfbafeca"):
                    require(rel in binaries, "unexpected native code")
                    binaries.remove(rel)
    require(not links and not binaries, "incomplete code or framework layout")
    for metadata, executable in [
        ("Resources/Info.plist", "Sparkle"),
        ("Updater.app/Contents/Info.plist", "Updater"),
        ("XPCServices/Downloader.xpc/Contents/Info.plist", "Downloader"),
        ("XPCServices/Installer.xpc/Contents/Info.plist", "Installer"),
    ]:
        info = plistlib.loads((app / version / metadata).read_bytes())
        require(info.get("CFBundleExecutable") == executable, "incorrect framework executable")


def verify(app, build, version, public_key):
    verify_tree(app)
    require(re.fullmatch(r"[1-9][0-9]*(?:\.[1-9][0-9]*)?", build), "invalid build number")
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "invalid release version")
    require(len(base64.b64decode(public_key, validate=True)) == 32, "invalid updater public key")
    contents = app / "Contents"
    service = contents / "Library/LoginItems/DaymailMailService.app/Contents"
    for folder, executable, identifier in [
        (contents, "Daymail", "local.daymail.client"),
        (service, "DaymailMailService", "local.daymail.client.mailservice"),
    ]:
        info = plistlib.loads((folder / "Info.plist").read_bytes())
        expected = dict(CFBundleExecutable=executable, CFBundleIdentifier=identifier, CFBundlePackageType="APPL",
                        CFBundleVersion=build, CFBundleShortVersionString=version, LSMinimumSystemVersion="26.0",
                        CFBundleIconFile="Daymail.icns")
        require(all(info.get(k) == v for k, v in expected.items()), "incorrect app or service metadata")
        require((folder / "Resources/Daymail.icns").stat().st_size > 0, "missing app icon")
        if folder == contents:
            require(info.get("SUPublicEDKey") == public_key, "unexpected updater key")
            require(info.get("SUFeedURL") == "https://github.com/DerDeathraven/daymail/releases/latest/download/appcast.xml",
                    "unexpected update feed")
            for key in ("DaymailDistributionBuild", "SURequireSignedFeed", "SURequireFeedBundleIdentifier",
                        "SUVerifyUpdateBeforeExtraction"):
                require(info.get(key) is True, "missing " + key)
    resources = contents / "Resources"
    require((resources / "ThirdPartyNotices.txt").stat().st_size > 0, "missing notices")
    browser = resources / "NewsletterBrowser"
    require(not (browser / "chrome-mac-arm64").exists(), "unexpected browser")
    for notice in ("LICENSE", "package/LICENSE", "package/NOTICE", "package/ThirdPartyNotices.txt"):
        require((browser / "playwright/driver" / notice).stat().st_size > 0, "missing browser notices")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), *sys.argv[2:])
