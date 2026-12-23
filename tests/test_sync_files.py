import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN_DIR = os.path.dirname(HERE)
SCRIPT = os.path.join(PLUGIN_DIR, "sync_files.py")
if PLUGIN_DIR not in sys.path:
    sys.path.insert(0, PLUGIN_DIR)

import sync_files


def sha(data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return hashlib.sha256(data).hexdigest()


def write_text(path, text):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as handle:
        handle.write(text)


def temp_leftovers(folder):
    return [name for name in os.listdir(folder) if name.startswith(".tern-")]


class ScanTests(unittest.TestCase):
    def test_scan_filters_symlinks_hidden_and_extensions(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            tempfile.TemporaryDirectory() as outside,
        ):
            root = os.path.realpath(tmp)
            write_text(os.path.join(tmp, ".obsidian", "app.json"), "{}")
            write_text(os.path.join(tmp, "a.md"), "one")
            write_text(os.path.join(tmp, "nested", "b.markdown"), "two")
            write_text(os.path.join(tmp, "nested", "c.APKG"), "pkg")
            write_text(os.path.join(tmp, "ignore.txt"), "no")
            write_text(os.path.join(tmp, ".hidden.md"), "no")
            write_text(os.path.join(tmp, ".hidden", "d.md"), "no")
            write_text(os.path.join(outside, "outside.md"), "outside")
            os.symlink(os.path.join(tmp, "a.md"), os.path.join(tmp, "link.md"))
            os.symlink(outside, os.path.join(tmp, "linkdir"))

            result = sync_files.scan({"path": tmp})
            self.assertEqual(result["root"], root)
            self.assertTrue(result["requireTag"])
            paths = [item["path"] for item in result["files"]]
            self.assertEqual(
                paths,
                [
                    os.path.join(root, "a.md"),
                    os.path.join(root, "nested", "b.markdown"),
                    os.path.join(root, "nested", "c.APKG"),
                ],
            )
            self.assertTrue(
                all(
                    isinstance(item["stamp"], str) and item["stamp"]
                    for item in result["files"]
                )
            )

            again = sync_files.scan({"path": root})
            self.assertEqual(result, again)
            write_text(os.path.join(tmp, "nested", "b.markdown"), "two changed")
            changed = sync_files.scan({"path": root})
            stamps = {item["path"]: item["stamp"] for item in result["files"]}
            new_stamps = {item["path"]: item["stamp"] for item in changed["files"]}
            self.assertNotEqual(
                stamps[os.path.join(root, "nested", "b.markdown")],
                new_stamps[os.path.join(root, "nested", "b.markdown")],
            )
            self.assertEqual(
                stamps[os.path.join(root, "a.md")],
                new_stamps[os.path.join(root, "a.md")],
            )

    def test_scan_standalone_without_obsidian(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_text(os.path.join(tmp, "note.md"), "x")
            write_text(os.path.join(tmp, ".obsidian_file"), "not a dir")
            result = sync_files.scan({"path": tmp})
            self.assertFalse(result["requireTag"])
            self.assertEqual(len(result["files"]), 1)

    def test_scan_direct_package_and_invalid_roots(self):
        with tempfile.TemporaryDirectory() as tmp:
            package = os.path.join(tmp, "deck.apkg")
            write_text(package, "pkg")
            result = sync_files.scan({"path": package})
            self.assertEqual(result["root"], os.path.realpath(package))
            self.assertFalse(result["requireTag"])
            self.assertEqual(
                [item["path"] for item in result["files"]], [os.path.realpath(package)]
            )

            markdown = os.path.join(tmp, "note.md")
            write_text(markdown, "x")
            with self.assertRaises(sync_files.SyncError):
                sync_files.scan({"path": markdown})
            with self.assertRaises(OSError):
                sync_files.scan({"path": os.path.join(tmp, "missing")})
            with self.assertRaises(sync_files.SyncError):
                sync_files.scan({"path": ""})

    def test_scan_relative_cwd_and_tilde(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_text(os.path.join(tmp, "vault", "sub", "note.md"), "x")
            relative = sync_files.scan(
                {"path": "sub", "cwd": os.path.join(tmp, "vault")}
            )
            self.assertEqual(
                relative["root"],
                os.path.realpath(os.path.join(tmp, "vault", "sub")),
            )
            with mock.patch.dict(os.environ, {"HOME": tmp, "USERPROFILE": tmp}):
                tilde = sync_files.scan({"path": "~/vault"})
            self.assertEqual(
                tilde["root"], os.path.realpath(os.path.join(tmp, "vault"))
            )


class WriteTests(unittest.TestCase):
    def test_replace_updates_content_atomically_and_preserves_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = os.path.realpath(tmp)
            target = os.path.join(root, "note.md")
            write_text(target, "old\n")
            os.chmod(target, 0o640)
            before = os.stat(target)

            result = sync_files.write(
                {
                    "root": root,
                    "path": target,
                    "expected": sha("old\n"),
                    "text": "new\n",
                }
            )
            after = os.stat(target)
            with open(target, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "new\n")
            self.assertEqual(stat.S_IMODE(after.st_mode), 0o640)
            if os.name != "nt":
                self.assertNotEqual(before.st_ino, after.st_ino)
            self.assertEqual(temp_leftovers(root), [])
            scanned = sync_files.scan({"path": root})
            self.assertEqual(scanned["files"][0]["stamp"], result["stamp"])

    def test_replace_conflict_leaves_file_and_permissions_untouched(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = os.path.realpath(tmp)
            target = os.path.join(root, "note.md")
            write_text(target, "current\n")
            os.chmod(target, 0o600)
            before = os.stat(target)
            with self.assertRaises(sync_files.SyncError):
                sync_files.write(
                    {
                        "root": root,
                        "path": target,
                        "expected": sha("stale\n"),
                        "text": "clobber\n",
                    }
                )
            with open(target, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "current\n")
            after = os.stat(target)
            self.assertEqual(before.st_ino, after.st_ino)
            self.assertEqual(stat.S_IMODE(after.st_mode), 0o600)
            self.assertEqual(temp_leftovers(root), [])

    def test_create_only_when_absent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = os.path.realpath(tmp)
            target = os.path.join(root, "Tern Flashcards.md")
            result = sync_files.write(
                {
                    "root": root,
                    "path": target,
                    "expected": "",
                    "text": "fresh\n",
                }
            )
            with open(target, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "fresh\n")
            scanned = sync_files.scan({"path": root})
            self.assertEqual(scanned["files"][0]["stamp"], result["stamp"])
            self.assertEqual(temp_leftovers(root), [])

            with self.assertRaises(sync_files.SyncError):
                sync_files.write(
                    {
                        "root": root,
                        "path": target,
                        "expected": "",
                        "text": "overwrite\n",
                    }
                )
            with open(target, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "fresh\n")

            missing = os.path.join(root, "missing.md")
            with self.assertRaises(sync_files.SyncError):
                sync_files.write(
                    {
                        "root": root,
                        "path": missing,
                        "expected": sha("x"),
                        "text": "x",
                    }
                )
            self.assertFalse(os.path.exists(missing))
            self.assertEqual(temp_leftovers(root), [])

    def test_rejects_symlinks_escape_non_markdown_and_bad_expected(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            tempfile.TemporaryDirectory() as outside,
        ):
            root = os.path.realpath(tmp)
            outside_file = os.path.join(outside, "secret.md")
            write_text(outside_file, "secret\n")
            symlink_file = os.path.join(root, "link.md")
            os.symlink(outside_file, symlink_file)
            symlink_dir = os.path.join(root, "linkdir")
            os.symlink(outside, symlink_dir)
            inner = os.path.join(root, "inner")
            write_text(os.path.join(inner, "note.md"), "inner\n")
            inner_link = os.path.join(root, "inner-link")
            os.symlink(inner, inner_link)
            non_markdown = os.path.join(root, "notes.txt")
            write_text(non_markdown, "text\n")
            package = os.path.join(root, "deck.apkg")
            write_text(package, "pkg")
            real = os.path.join(root, "real.md")
            write_text(real, "real\n")

            cases = [
                {
                    "root": root,
                    "path": symlink_file,
                    "expected": sha("secret\n"),
                    "text": "x",
                },
                {
                    "root": root,
                    "path": os.path.join(symlink_dir, "new.md"),
                    "expected": "",
                    "text": "x",
                },
                {
                    "root": root,
                    "path": os.path.join(inner_link, "note.md"),
                    "expected": sha("inner\n"),
                    "text": "x",
                },
                {
                    "root": root,
                    "path": os.path.join(root, "..", "escape.md"),
                    "expected": "",
                    "text": "x",
                },
                {"root": package, "path": package, "expected": "", "text": "x"},
                {
                    "root": root,
                    "path": non_markdown,
                    "expected": sha("text\n"),
                    "text": "x",
                },
                {"root": root, "path": real, "expected": "not-a-hash", "text": "x"},
            ]
            for params in cases:
                with (
                    self.subTest(params=params),
                    self.assertRaises(sync_files.SyncError),
                ):
                    sync_files.write(params)
            with open(outside_file, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "secret\n")
            self.assertFalse(os.path.exists(os.path.join(outside, "new.md")))
            with open(
                os.path.join(inner, "note.md"), "r", encoding="utf-8", newline=""
            ) as handle:
                self.assertEqual(handle.read(), "inner\n")
            with open(non_markdown, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "text\n")
            with open(real, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "real\n")
            self.assertEqual(temp_leftovers(root), [])

    def test_root_replaced_by_symlink_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = os.path.realpath(tmp)
            vault = os.path.join(base, "vault")
            os.mkdir(vault)
            target = os.path.join(vault, "note.md")
            write_text(target, "old\n")
            moved = os.path.join(base, "moved")
            os.rename(vault, moved)
            os.symlink(moved, vault)
            with self.assertRaises(sync_files.SyncError):
                sync_files.write(
                    {
                        "root": vault,
                        "path": target,
                        "expected": sha("old\n"),
                        "text": "new\n",
                    }
                )
            with open(
                os.path.join(moved, "note.md"), "r", encoding="utf-8", newline=""
            ) as handle:
                self.assertEqual(handle.read(), "old\n")
            self.assertEqual(temp_leftovers(moved), [])


class CliTests(unittest.TestCase):
    def run_cli(self, op, payload):
        return subprocess.run(
            [sys.executable, "-I", SCRIPT, op],
            input=payload,
            text=True,
            capture_output=True,
            timeout=20,
            check=False,
        )

    def test_cli_success_and_errors(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_text(os.path.join(tmp, "note.md"), "x")
            result = self.run_cli("scan", json.dumps({"path": tmp}))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            decoded = json.loads(result.stdout)
            self.assertEqual(decoded["root"], os.path.realpath(tmp))

            failed = self.run_cli(
                "scan", json.dumps({"path": os.path.join(tmp, "missing")})
            )
            self.assertNotEqual(failed.returncode, 0)
            self.assertEqual(failed.stdout, "")
            self.assertTrue(failed.stderr.strip())

            bad_json = self.run_cli("scan", "{")
            self.assertNotEqual(bad_json.returncode, 0)
            self.assertEqual(bad_json.stdout, "")
            self.assertIn("Invalid JSON", bad_json.stderr)

            root = os.path.realpath(tmp)
            target = os.path.join(root, "note.md")
            written = self.run_cli(
                "write",
                json.dumps(
                    {
                        "root": root,
                        "path": target,
                        "expected": sha("x"),
                        "text": "y",
                    }
                ),
            )
            self.assertEqual(written.returncode, 0, written.stderr)
            self.assertIn("stamp", json.loads(written.stdout))
            with open(target, "r", encoding="utf-8", newline="") as handle:
                self.assertEqual(handle.read(), "y")


if __name__ == "__main__":
    unittest.main()
