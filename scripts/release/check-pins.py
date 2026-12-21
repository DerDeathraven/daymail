"""Verify the release trust chain. Use --update only after reviewing the diff."""
import argparse
import hashlib
from pathlib import Path
import plistlib
import re
import sys

sys.dont_write_bytecode = True
from policy import APPLE, SPARKLE, FEED, digest, require

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--update", action="store_true", help="Refresh reviewed tool checksums")
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
policy = root / "scripts/release/policy.py"
workflows = root / ".github/workflows"
pipeline = workflows / "daymail-dmg.yml"
info = plistlib.loads((root / "Daymail-Info.plist").read_bytes())

require(info["SUFeedURL"] == FEED and all(info[k] is True for k in (
    "SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction",
    "SUEnableAutomaticChecks", "SUAutomaticallyUpdate")), "Review the installed update policy")
require(re.findall(r"^  UPDATE_PUBLIC_KEY: (\S+)$", pipeline.read_text(), re.M) == [info["SUPublicEDKey"]],
        "The signer must match the installed public key")

for file in workflows.glob("*.y*ml"):
    data = file.read_text()
    require(not re.search(r"\bpull_request_target\b", data), "Unexpected privileged PR trigger")
    for action in re.findall(r"\buses:\s*(\S+)", data):
        require(re.fullmatch(r"actions/(checkout|download-artifact|upload-artifact)@[a-f0-9]{40}", action),
                "Use a reviewed, SHA-pinned action in " + file.name)

pins = "PINS = {\n"
for name in APPLE + SPARKLE:
    path = root / name
    require(path.is_file() and not path.is_symlink(), "Invalid tool " + name)
    pins += f'    "{name}": "{digest(path)}",\n'
pins += "}"
source, count = re.subn(r"^PINS = \{.*?^\}", pins, policy.read_text(), flags=re.M | re.S)
require(count == 1, "Missing release tool manifest")
pin = hashlib.sha256(source.encode()).hexdigest()
workflow, count = re.subn(r"^  POLICY_SHA256: \S+$", "  POLICY_SHA256: " + pin,
                          pipeline.read_text(), flags=re.M)
require(count == 1, "Missing release policy pin")
for file, expected in ((policy, source), (pipeline, workflow)):
    if file.read_text() != expected:
        require(args.update, "Release tools changed. Review first, then run check-pins.py --update")
        file.write_text(expected)
        print("Updated", file.name)
print("Daymail release tool pins verified")
