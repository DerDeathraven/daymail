"""Read the same public settings, DMG and feed that a visitor can see. No tokens."""
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from policy import FEED, REPO, TAG, digest, require

# This release predates GitHub immutability and uses the previous Sparkle XML layout.
LEGACY = {
    "appcast.xml": "e0ab29b976f028af0fd1ae582cbd4bef31659b554bed24771b2fd087128da087",
    "Daymail.dmg": "75141d8a4db37560715ae568f833aaf8b71efb73ec3c1ce80e53b779fdb31435",
    "Daymail.dmg.sha256": "0c6764a2988f7ef0d2db44a7a1bd8772311343fc78efbfcca214c851ee72b443",
}
CURL = ["curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https",
        "--retry", "3", "--max-time", "120"]


def public(path):
    return json.loads(subprocess.check_output([*CURL, f"https://api.github.com/repos/{REPO}/{path}"]))


def protections(name):
    path = "environments/" + name
    env = public(path)
    rules = public(path + "/deployment-branch-policies")
    require(env["deployment_branch_policy"]["custom_branch_policies"] and rules["total_count"] == 1 and
            [(p["name"], p["type"]) for p in rules["branch_policies"]] == [("main", "branch")],
            "Unexpected deployment branches for " + name)
    reviewers = [r for r in env["protection_rules"] if r["type"] == "required_reviewers"]
    if not reviewers or env.get("can_admins_bypass", True):
        print("::warning::Review required approval and admin bypass for " + name)
    if reviewers:
        require([(v["type"], v["reviewer"]["id"]) for v in reviewers[0]["reviewers"]] == [("User", 55985926)],
                "Unexpected release reviewers for " + name)


def monitor(folder):
    release = public("releases/latest")
    tag = release["tag_name"]
    match = TAG.fullmatch(tag)
    require(match and not release["draft"] and not release["prerelease"], "Unknown latest release")
    ref = public("git/ref/tags/" + tag)["object"]
    require(ref["type"] == "commit" and ref["sha"] == release["target_commitish"], "Tag mismatch")
    assets = {a["name"]: a["digest"] for a in release["assets"]}
    require(len(release["assets"]) == 3 and assets.keys() == LEGACY.keys(), "Unexpected release files")
    history = public("releases?per_page=100")
    for previous in history:
        old = TAG.fullmatch(previous["tag_name"])
        if old:
            require((int(old[2]), int(old[3])) <= (int(match[2]), int(match[3])) and
                    (match[1] == "signed" or old[1] != "signed"), "Latest release moved backwards")
    if tag == "daymail-preview-9-1":
        require(ref["sha"] == "34f341ffcbf43ecd3850598fe9459c117472b01a" and
                assets == {n: "sha256:" + value for n, value in LEGACY.items()}, "Legacy release changed")
    else:
        require(release.get("immutable") and int(match[2]) > 9, "Expected an immutable newer release")
    for name, url, limit in [
        ("Daymail.dmg", "https://jlcd.de/daymail/download", 2**31 - 1),
        ("appcast.xml", FEED, 8192),
        ("Daymail.dmg.sha256", f"https://github.com/{REPO}/releases/latest/download/Daymail.dmg.sha256", 128),
    ]:
        path = folder / name
        subprocess.run([*CURL, "--max-filesize", str(limit), "-o", str(path), url], check=True)
        require(assets[name] == "sha256:" + digest(path), "Unexpected public download for " + name)
        print("Verified", name, assets[name])
    if tag != "daymail-preview-9-1":
        key = plistlib.loads(Path("Daymail-Info.plist").read_bytes())["SUPublicEDKey"]
        version = re.match(r"Daymail (\d+\.\d+\.\d+) ", release["name"], re.ASCII)
        require(version, "Unknown version")
        subprocess.run(["node", "scripts/release/verify-feed.mjs", str(folder), tag, version[1],
                        assets["Daymail.dmg"][7:], key], check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        monitor(Path(work))
    protections("daymail-release")
    if "daymail-apple" in {e["name"] for e in public("environments")["environments"]}:
        protections("daymail-apple")
    rules = {r["type"]: r.get("parameters", {}) for r in public("rules/branches/main")}
    require({"deletion", "non_fast_forward", "pull_request", "required_status_checks"} <= rules.keys(),
            "Missing main protections")
    checks = rules["required_status_checks"]
    require(checks["strict_required_status_checks_policy"] and any(
        c["context"] == "Daymail preflight" and c.get("integration_id") == 15368
        for c in checks["required_status_checks"]), "Missing required GitHub Actions preflight")
    print("Verified Daymail public release and main protections")
