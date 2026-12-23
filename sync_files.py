"""Scan and compare-and-swap write helpers for linked local Flashcards folders."""

import hashlib
import json
import os
import re
import stat
import sys
import tempfile

SCAN_EXTS = (".md", ".markdown", ".apkg")
MD_EXTS = (".md", ".markdown")
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")


class SyncError(ValueError):
    pass


def _stamp(info):
    return f"{info.st_mtime_ns}:{info.st_ino}:{info.st_size}"


def _identity(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def _within(root, path):
    try:
        return os.path.commonpath((root, path)) == root and path != root
    except ValueError:
        return False


def _resolve(raw, cwd):
    if not isinstance(raw, str) or raw == "":
        raise SyncError("Path is required")
    path = os.path.expanduser(raw)
    if not os.path.isabs(path):
        base = cwd if isinstance(cwd, str) and cwd else os.getcwd()
        path = os.path.join(os.path.expanduser(base), path)
    return os.path.realpath(path)


def scan(params):
    root = _resolve(params.get("path"), params.get("cwd"))
    info = os.lstat(root)
    if stat.S_ISREG(info.st_mode):
        if os.path.splitext(root)[1].lower() != ".apkg":
            raise SyncError("Path must be a folder or .apkg file: " + root)
        return {
            "root": root,
            "requireTag": False,
            "files": [{"path": root, "stamp": _stamp(info)}],
        }
    if not stat.S_ISDIR(info.st_mode):
        raise SyncError("Path must be a folder or .apkg file: " + root)
    try:
        require_tag = stat.S_ISDIR(os.lstat(os.path.join(root, ".obsidian")).st_mode)
    except FileNotFoundError:
        require_tag = False
    files = []
    for base, dirs, names in os.walk(root, followlinks=False):
        dirs[:] = [
            d
            for d in dirs
            if not d.startswith(".") and not os.path.islink(os.path.join(base, d))
        ]
        for name in names:
            if (
                name.startswith(".")
                or os.path.splitext(name)[1].lower() not in SCAN_EXTS
            ):
                continue
            path = os.path.join(base, name)
            try:
                info = os.lstat(path)
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode):
                files.append({"path": path, "stamp": _stamp(info)})
    files.sort(key=lambda item: item["path"])
    return {"root": root, "requireTag": require_tag, "files": files}


def _root(raw):
    if not isinstance(raw, str) or not raw:
        raise SyncError("Root is required")
    root = os.path.abspath(os.path.expanduser(raw))
    info = os.lstat(root)
    if os.path.realpath(root) != root or not stat.S_ISDIR(info.st_mode):
        raise SyncError("Root must be a canonical folder: " + root)
    return root


def _target(root, raw):
    if not isinstance(raw, str) or not os.path.isabs(raw):
        raise SyncError("Write path must be absolute: " + str(raw))
    target = os.path.abspath(raw)
    if not _within(root, target) or os.path.splitext(target)[1].lower() not in MD_EXTS:
        raise SyncError("Not a Markdown file under sync folder: " + raw)
    parent = os.path.dirname(target)
    if os.path.realpath(parent) != parent:
        raise SyncError("Refusing to write through symlink: " + raw)
    try:
        info = os.lstat(target)
    except FileNotFoundError:
        return target, None
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        raise SyncError("Refusing to write a symlink or non-regular file: " + target)
    return target, info


def _hash_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _publish(root, target, data, expected, baseline):
    parent = os.path.dirname(target)
    if baseline is None:
        mask = os.umask(0o077)
        os.umask(mask)
        mode = 0o666 & ~mask
    else:
        mode = stat.S_IMODE(baseline.st_mode)
    fd, tmp = tempfile.mkstemp(prefix=".tern-", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        stamp = _stamp(os.lstat(tmp))
        if os.path.realpath(root) != root or os.path.realpath(parent) != parent:
            raise SyncError("Sync folder changed during write: " + root)
        if expected == "":
            try:
                os.link(tmp, target)
            except FileExistsError:
                raise SyncError(
                    "File changed on disk: " + target + " already exists"
                ) from None
        else:
            current = os.lstat(target)
            if (
                stat.S_ISLNK(current.st_mode)
                or not stat.S_ISREG(current.st_mode)
                or _identity(current) != _identity(baseline)
            ):
                raise SyncError("File changed on disk: " + target)
            digest = _hash_file(target)
            after = os.lstat(target)
            if _identity(after) != _identity(current) or digest != expected:
                raise SyncError("File changed on disk: " + target)
            os.replace(tmp, target)
            tmp = None
        return {"stamp": stamp}
    finally:
        if fd != -1:
            os.close(fd)
        if tmp is not None:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def write(params):
    root = _root(params.get("root"))
    target, baseline = _target(root, params.get("path"))
    text = params.get("text")
    if not isinstance(text, str):
        raise SyncError("text must be a string")
    expected = params.get("expected")
    if not isinstance(expected, str) or (expected and not HEX64.fullmatch(expected)):
        raise SyncError("expected must be empty or a SHA-256 hex digest")
    expected = expected.lower()
    if expected == "":
        if baseline is not None:
            raise SyncError("File changed on disk: " + target + " already exists")
    elif baseline is None:
        raise SyncError("File changed on disk: " + target + " no longer exists")
    return _publish(root, target, text.encode("utf-8"), expected, baseline)


def main(argv):
    if len(argv) != 2 or argv[1] not in ("scan", "write"):
        sys.stderr.write("Usage: sync_files.py <scan|write>\n")
        return 2
    try:
        params = json.loads(sys.stdin.read())
        if not isinstance(params, dict):
            raise SyncError("Input must be a JSON object")
        result = scan(params) if argv[1] == "scan" else write(params)
        sys.stdout.write(
            json.dumps(result, ensure_ascii=True, separators=(",", ":")) + "\n"
        )
        return 0
    except json.JSONDecodeError as exc:
        sys.stderr.write(f"Invalid JSON input: {exc}\n")
        return 1
    except (OSError, ValueError) as exc:
        sys.stderr.write(str(exc) + "\n")
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
