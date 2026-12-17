"""Exercise publication offline. Never create a remote release or tag."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import release


def record(tag, draft=False, body=""):
    return dict(tag_name=tag, draft=draft, prerelease="-" in tag, body=body, assets=[], html_url=tag)


class VersionTests(unittest.TestCase):
    def test_order_and_invalid_versions(self):
        tags = ["v1.2.3-beta.2", "v1.2.3-beta.10", "v1.2.3-rc.1", "v1.2.3", "v1.10.0"]
        self.assertEqual(sorted(reversed(tags), key=release.version_key), tags)
        for tag in ["v1", "1.0.0", "v0.0.0", "v01.2.3", "v1.0.0-rc.0", "v1.0.0-beta.01",
                    "v1.0.0-rc", "v1.0.0-alpha.1", "v1.0.0\nlatest=true", "v65535.0.0"]:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                release.version_key(tag)

    def test_reachable_published_predecessors(self):
        tags = ["v1.1.0", "v1.2.0-beta.1", "v1.2.0-rc.1", "v2.0.0", "other"]
        items = [record(tag) for tag in tags] + [record("v1.1.1", draft=True), record("v1.1.2")]
        ancestors = set(tags + ["v1.1.1"])
        self.assertEqual(release.previous_tag("v1.2.0", items, ancestors), "v1.1.0")
        self.assertEqual(release.previous_tag("v1.2.0-rc.1", items, ancestors), "v1.2.0-beta.1")
        self.assertEqual(release.previous_tag("v1.0.0", items, ancestors), "")

    @patch("release.run")
    def test_prepare_annotated_tag(self, run):
        run.side_effect = [json.dumps({"object": {"type": "tag", "sha": "tag-id"}}),
                           json.dumps({"object": {"type": "commit", "sha": "abc"}}),
                           "abc", json.dumps([[], [record("v1.0.0")]]), "v1.0.0\nv1.0.1"]
        with TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            with patch.dict(os.environ, GITHUB_OUTPUT=str(output)):
                release.prepare("v1.0.1")
            self.assertEqual(output.read_text(), "version=1.0.1\nprevious=v1.0.0\ncommit=abc\n")


class ChangelogTests(unittest.TestCase):
    root = Path(__file__).resolve().parents[1]

    def notes(self, tag, text=None, previous="", *, error=None):
        with TemporaryDirectory() as tmp:
            if text is not None:
                Path(tmp, "CHANGELOG.md").write_text(text, encoding="utf-8")
            result = subprocess.run(
                [sys.executable, "-B", self.root / "scripts/generate-changelog.py", tag, previous],
                cwd=tmp if text is not None else self.root,
                env=dict(os.environ, GITHUB_REPOSITORY="test/plio", GITHUB_SERVER_URL="https://github.com"),
                capture_output=True, text=True, encoding="utf-8",
            )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn(error, result.stderr)
        return result.stdout

    def test_first_release(self):
        result = self.notes("v1.0.0")
        for phrase in ["首个正式版", "Plio Stack", "图片文字搜索", "临时签名", "未签名", "SHA256SUMS.txt"]:
            self.assertIn(phrase, result)
        for phrase in ["Unreleased", "预发布版本", "/compare/"]:
            self.assertNotIn(phrase, result)

    def test_one_release_can_describe_many_features_without_git_history(self):
        body = "### 新功能\n\n- **卡片** 原位编辑\n- 图片旋转\n\n### 问题修复\n\n- 修复粘贴"
        text = ("## Unreleased\n草稿\n## 1.1.10\n其他版本\n## 1.1.1\n"
                f"{body}\n<!-- 编辑备注 -->\n## 1.1.0\n旧功能")
        result = self.notes("v1.1.1", text, "v1.1.0")
        self.assertEqual(result.split("\n\n## 下载安装")[0], body)
        self.assertIn("https://github.com/test/plio/compare/v1.1.0...v1.1.1", result)
        self.assertNotIn("旧功能", result)

    def test_stable_never_uses_unreleased_or_similar_versions(self):
        text = "## Unreleased\n尚未发布\n## 1.1.10\n维护\n## 1.1.1-rc.1\n预览"
        self.notes("v1.1.1", text, error="缺少「## 1.1.1」")

    def test_wrong_heading_level_cannot_silently_truncate_notes(self):
        text = "## 1.1.0\n更新简介\n## 新功能\n- 图片旋转"
        self.notes("v1.1.0", text, error="功能分类请用三级标题")

    def test_empty_and_duplicate_sections_block_publication(self):
        for empty in ["  ", "### 新功能\n", "<!-- 编辑备忘\n- 待写 -->"]:
            with self.subTest(empty=empty):
                self.notes("v1.1.0", f"## 1.1.0\n{empty}\n## 1.0.0\n旧内容", error="缺少正文")
        self.notes("v1.1.0", "## 1.1.0\n内容\n## 1.1.0\n另一条", error="重复")

    def test_prerelease_prefers_its_own_section_then_unreleased(self):
        text = "## Unreleased\n新功能\n## 1.0.0\n旧版"
        beta = self.notes("v1.1.0-beta.1", text)
        self.assertIn("预发布版本", beta)
        self.assertIn("新功能", beta)
        self.assertNotIn("旧版", beta)
        candidate = self.notes("v1.1.0-rc.1", text + "\n## 1.1.0-rc.1\n修正动画", "v1.1.0-beta.1")
        self.assertIn("修正动画", candidate)
        self.assertNotIn("新功能", candidate)
        self.assertIn("/compare/v1.1.0-beta.1...v1.1.0-rc.1", candidate)
        self.notes("v1.1.0-rc.1", text + "\n## 1.1.0-rc.1\n", error="缺少正文")
        self.notes("v1.1.0-rc.1", "## Unreleased\n\n## 1.1.0\n正式版", error="缺少正文")


class PublishTests(unittest.TestCase):
    tag = "v1.0.0"

    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.packages = Path(temp.name) / "packages"
        self.packages.mkdir()
        self.notes = Path(temp.name) / "notes.md"
        self.notes.write_text("更新说明", encoding="utf-8")
        self.items = []
        self.commands = []
        self.corrupt = False
        self.remote = "abc"
        mock = patch("release.run", side_effect=self.command)
        mock.start()
        self.addCleanup(mock.stop)

    def command(self, *args, stdin=None):
        if args[0] == "git":
            return "abc"
        if args[1] == "api":
            if "/git/ref/" in args[-1]:
                return json.dumps({"object": {"type": "commit", "sha": self.remote}})
            return json.dumps([self.items])
        self.commands.append(args)
        if args[2] == "create":
            self.assertIn("--draft", args)
            self.items.append(record(self.tag, draft=True, body=stdin))
        elif args[2] == "upload":
            draft = self.items[-1]
            self.assertTrue(draft["draft"])
            draft["assets"] = []
            for path in self.packages.iterdir():
                self.assertIn(str(path), args)
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                draft["assets"].append(dict(name=path.name, state="uploaded",
                                            digest="bad" if self.corrupt else "sha256:" + digest))
        elif args[2] == "edit":
            self.assertEqual(stdin, self.notes.read_text(encoding="utf-8").strip())
            self.assertIn("--draft=false", args)
            self.items[-1]["draft"] = False
        else:
            self.fail(args)

    def publish(self):
        for suffix in ("macOS-arm64.dmg", "macOS-arm64.zip", "Windows-x64.exe"):
            (self.packages / f"Plio-{self.tag[1:]}-{suffix}").write_bytes(suffix.encode())
        release.publish(self.tag, self.packages, self.notes, "abc")

    def clean_generated(self):
        for name in ("SHA256SUMS.txt", "update-manifest.json", "update-manifest.json.sig"):
            path = self.packages / name
            if path.exists():
                path.unlink()

    def test_stable(self):
        self.notes.write_text("### 新功能\n\n- 自动更新\n\n## 下载安装\n\n- macOS", encoding="utf-8")
        with patch.dict(os.environ, GITHUB_REPOSITORY="mangatal/plio", PLIO_UPDATE_SIGNING_KEY=""):
            self.publish()
        self.assertIn("--latest=true", self.commands[-1])
        self.assertIn("--prerelease=false", self.commands[-1])
        self.assertEqual(len((self.packages / "SHA256SUMS.txt").read_text().splitlines()), 3)
        manifest = json.loads((self.packages / "update-manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["schema"], 1)
        self.assertEqual(manifest["version"], "1.0.0")
        self.assertEqual(manifest["tag"], "v1.0.0")
        self.assertEqual(manifest["notes"], "### 新功能\n\n- 自动更新")
        self.assertEqual(manifest["min_db_schema"], 7)
        self.assertEqual(
            manifest["assets"]["macos_arm64"]["url"],
            "https://github.com/mangatal/plio/releases/download/v1.0.0/Plio-1.0.0-macOS-arm64.zip",
        )
        self.assertEqual(
            manifest["assets"]["windows_x64"]["url"],
            "https://github.com/mangatal/plio/releases/download/v1.0.0/Plio-1.0.0-Windows-x64.exe",
        )
        self.assertFalse((self.packages / "update-manifest.json.sig").exists())

    def test_stable_with_ed25519_signature(self):
        with TemporaryDirectory() as key_dir:
            key_path = Path(key_dir) / "ed25519.pem"
            pub_path = Path(key_dir) / "ed25519.pub.pem"
            subprocess.check_call(
                ["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(key_path)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            subprocess.check_call(
                ["openssl", "pkey", "-in", str(key_path), "-pubout", "-out", str(pub_path)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            with patch.dict(os.environ, PLIO_UPDATE_SIGNING_KEY=key_path.read_text(encoding="utf-8")):
                self.publish()
            sig_b64 = (self.packages / "update-manifest.json.sig").read_text(encoding="ascii").strip()
            import base64
            sig_raw = Path(key_dir) / "manifest.sig"
            sig_raw.write_bytes(base64.b64decode(sig_b64))
            subprocess.check_call(
                ["openssl", "pkeyutl", "-verify", "-pubin", "-inkey", str(pub_path),
                 "-rawin", "-in", str(self.packages / "update-manifest.json"),
                 "-sigfile", str(sig_raw)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )

    def test_prerelease(self):
        self.tag = "v1.1.0-beta.3"
        self.publish()
        self.assertIn("--latest=false", self.commands[-1])
        self.assertIn("--prerelease=true", self.commands[-1])
        self.assertFalse((self.packages / "update-manifest.json").exists())

    def test_backport_does_not_replace_latest(self):
        self.items.append(record("v1.1.0"))
        self.publish()
        self.assertIn("--latest=false", self.commands[-1])

    def test_incomplete_packages(self):
        (self.packages / "Plio-1.0.0-Windows-x64.exe").write_bytes(b"exe")
        with self.assertRaisesRegex(ValueError, "exactly"):
            release.publish(self.tag, self.packages, self.notes, "abc")
        self.assertFalse(self.commands)

    def test_different_checkout(self):
        with self.assertRaisesRegex(ValueError, "prepared commit"):
            release.publish(self.tag, self.packages, self.notes, "other")
        self.assertFalse(self.commands)

    def test_moved_tag(self):
        self.remote = "new"
        with self.assertRaisesRegex(ValueError, "no longer points"):
            self.publish()
        self.assertFalse(self.commands)

    def test_manual_draft(self):
        self.items.append(record(self.tag, draft=True, body="manual"))
        with self.assertRaisesRegex(ValueError, "Refusing"):
            self.publish()
        self.assertFalse(self.commands)

    def test_damaged_upload_retry_and_protect_published(self):
        self.corrupt = True
        with self.assertRaisesRegex(ValueError, "verification failed"):
            self.publish()
        self.assertTrue(self.items[-1]["draft"])
        self.corrupt = False
        self.clean_generated()
        self.publish()
        self.assertIn("--clobber", self.commands[-2])
        self.assertFalse(self.items[-1]["draft"])
        self.clean_generated()
        with self.assertRaisesRegex(ValueError, "Refusing"):
            self.publish()
        self.assertEqual([cmd[2] for cmd in self.commands], ["create", "upload", "upload", "edit"])
