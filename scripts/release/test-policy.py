"""Offline release policy checks. All GitHub calls are mocked."""
import base64
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
import policy


class ReleasePolicyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(temp.name)
        env = dict(GITHUB_REPOSITORY=policy.REPO, GITHUB_REF="refs/heads/main", GITHUB_SHA="a" * 40,
                   GITHUB_RUN_NUMBER="10", GITHUB_RUN_ATTEMPT="2", CHANNEL="preview", GITHUB_OUTPUT="out",
                   GITHUB_JOB="build", GITHUB_ACTOR="owner", GITHUB_TRIGGERING_ACTOR="owner",
                   GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_ACTOR_ID="55985926")
        self.api = {"commits/main": {"sha": env["GITHUB_SHA"]},
                    "git/matching-refs/tags/daymail-preview-10-2": [],
                    "git/matching-refs/tags/daymail-signed-10-2": [],
                    "contents/Daymail.xcodeproj/project.pbxproj?ref=" + env["GITHUB_SHA"]:
                        {"content": base64.b64encode(b"MARKETING_VERSION = 0.10.0;")}}
        for stub in (patch.dict(os.environ, env, clear=True), patch.object(policy, "subprocess"),
                     patch("sys.stdout"),
                     patch.object(policy, "api", side_effect=self.api.__getitem__)):
            stub.start()
            self.addCleanup(stub.stop)
        policy.subprocess.check_output.return_value = "daymail-preview-9-10\n"

    def test_build_and_publish_retry(self):
        project = Path("Daymail.xcodeproj/project.pbxproj")
        project.parent.mkdir()
        project.write_text("MARKETING_VERSION = 0.10.0;\n" * 2)
        policy.gate()
        self.assertEqual(Path("out").read_text().splitlines(),
                         ["tag=daymail-preview-10-2", "build=10.2", "version=0.10.0"])
        project.write_text(project.read_text() + "MARKETING_VERSION = 0.9.9;\n")
        self.assertRaises(SystemExit, policy.gate)
        # Re-running only promotion must retain the previously built tag.
        self.assertEqual(policy.check_tag("daymail-signed-10-1", "signed", 10, 2,
                                          ["daymail-preview-9-10"]), "10.1")

    def test_reject_stale_duplicate_or_downgraded_build(self):
        for tag, released in (("daymail-signed-10-2", []), ("daymail-preview-9-2", []),
                              ("daymail-preview-10-3", []), ("daymail-preview-10-0", []),
                              ("daymail-preview-10-2", ["daymail-signed-9-1"]),
                              ("daymail-preview-10-2", ["daymail-preview-10-2"]),
                              ("daymail-preview-10-1", ["daymail-preview-10-2"]),
                              ("daymail-preview-10-2", ["daymail-preview-11-1"])):
            with self.subTest(tag=tag, released=released):
                self.assertRaises(SystemExit, policy.check_tag, tag, "preview", 10, 2, released)

    def test_release_metadata_and_stale_head(self):
        os.environ.update(RELEASE_TAG="daymail-preview-10-2", MARKETING_VERSION="0.10.0",
                          BUILD_NUMBER="10.2", DMG_SHA="b" * 64)
        policy.gate()
        for key, value in (("GITHUB_REF", "refs/heads/dev"), ("GITHUB_REPOSITORY", "fork/daymail"),
                           ("GITHUB_SHA", "c" * 40), ("MARKETING_VERSION", "0.10.1"),
                           ("BUILD_NUMBER", "10.1"), ("DMG_SHA", "bad")):
            with self.subTest(key=key), patch.dict(os.environ, {key: value}):
                self.assertRaises(SystemExit, policy.gate)

    def test_owner_dispatch_and_fresh_tag_required(self):
        os.environ.update(RELEASE_TAG="daymail-preview-10-2", MARKETING_VERSION="0.10.0",
                          BUILD_NUMBER="10.2", DMG_SHA="b" * 64)
        for job in ("sign", "publish", "apple"):
            os.environ["GITHUB_JOB"] = job
            policy.gate()
            for key, value in (("GITHUB_ACTOR_ID", "123"), ("GITHUB_TRIGGERING_ACTOR", "other"),
                               ("GITHUB_EVENT_NAME", "push")):
                with self.subTest(job=job, key=key), patch.dict(os.environ, {key: value}):
                    self.assertRaises(SystemExit, policy.gate)
        self.api["git/matching-refs/tags/daymail-preview-10-2"] = [{"ref": "refs/tags/daymail-preview-10-2"}]
        self.assertRaises(SystemExit, policy.gate)

    def test_only_one_regular_image(self):
        folder = Path("input")
        folder.mkdir()
        image = folder / "Daymail.dmg"
        image.write_bytes(b"fixture")
        self.assertEqual(policy.candidate(folder), hashlib.sha256(b"fixture").hexdigest())
        Path("alias").symlink_to(folder)
        self.assertRaises(SystemExit, policy.candidate, Path("alias"))
        (folder / "extra").write_bytes(b"extra")
        self.assertRaises(SystemExit, policy.candidate, folder)
        (folder / "extra").unlink()
        os.link(image, "other")
        self.assertRaises(SystemExit, policy.candidate, folder)
        image.unlink()
        image.symlink_to("../other")
        self.assertRaises(SystemExit, policy.candidate, folder)
        image.unlink()
        image.touch()
        self.assertRaises(SystemExit, policy.candidate, folder)

    def test_publication_is_bound_to_commit_and_immutable_assets(self):
        folder = Path("release")
        folder.mkdir()
        names = ["Daymail.dmg", "Daymail.dmg.sha256", "appcast.xml"]
        for name in names:
            (folder / name).write_bytes(name.encode())
        assets = [{"name": n, "digest": "sha256:" + policy.digest(folder / n)} for n in names]
        tag = "daymail-signed-10-2"
        commit = os.environ["GITHUB_SHA"]
        os.environ.update(RELEASE_TAG=tag, CHANNEL="signed", MARKETING_VERSION="0.10.0",
                          BUILD_NUMBER="10.2", DMG_SHA=policy.digest(folder / names[0]))
        release = dict(immutable=True, target_commitish=commit, assets=assets)
        self.api[f"releases/tags/{tag}"] = release
        self.api[f"git/ref/tags/{tag}"] = {"object": {"type": "commit", "sha": commit}}
        os.environ["GITHUB_JOB"] = "publish"
        policy.publish()
        command = policy.subprocess.run.call_args.args[0]
        self.assertEqual(command[:7], ["gh", "release", "create", tag, *names])
        self.assertEqual(command[command.index("--target") + 1], commit)
        wrong_digest = [*assets[:-1], dict(assets[-1], digest="sha256:" + "0" * 64)]
        for invalid in (dict(immutable=False), dict(target_commitish="main"),
                        dict(assets=assets[:-1]), dict(assets=wrong_digest)):
            with self.subTest(invalid=invalid), patch.dict(release, invalid):
                self.assertRaises(SystemExit, policy.publish)
        policy.subprocess.run.reset_mock()
        (folder / "Daymail.dmg").write_bytes(b"changed")
        self.assertRaises(SystemExit, policy.publish)
        policy.subprocess.run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
