#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["anki==26.11"]
# ///
"""Read Anki .apkg files as Tern study cards and export new .apkg files."""

from __future__ import annotations

import contextlib
import datetime as dt
import hashlib
import html
import json
import os
import re
import shutil
import sys
import tempfile
import time
import urllib.parse
from html.parser import HTMLParser

from anki.collection import (
    Collection,
    ExportAnkiPackageOptions,
    ImportAnkiPackageOptions,
    ImportAnkiPackageRequest,
)
from anki.errors import AnkiException

MAX_STDOUT_BYTES = 16 * 1024 * 1024
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg", ".avif", ".ico"}
ANSWER_HR_RE = re.compile(
    r"<hr\b[^>]*\bid\s*=\s*[\"']?answer[\"']?[^>]*>", re.IGNORECASE
)
IMAGE_RE = re.compile(
    r"!\[([^\]\n]*)\]\(\s*(?:<([^>\n]+)>|([^)\s\n]+))(?:\s+[\"'][^\"']*[\"'])?\s*\)"
    r"|<img\b[^>]*?\bsrc\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s>]+))[^>]*>",
    re.IGNORECASE,
)
ALT_ATTR_RE = re.compile(
    r"\balt\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s>]+))", re.IGNORECASE
)


# Paths and cache


def _resolve_path(path: str, cwd: str | None = None) -> str:
    if not isinstance(path, str) or not path.strip():
        raise ValueError("Missing path")
    value = os.path.expanduser(path.strip())
    if not os.path.isabs(value):
        base = cwd.strip() if isinstance(cwd, str) and cwd.strip() else os.getcwd()
        value = os.path.join(os.path.expanduser(base), value)
    return os.path.abspath(value)


def _media_cache_root() -> str:
    raw = os.environ.get("TERN_PLUGIN_DATA", "").strip()
    base = (
        os.path.expanduser(raw)
        if raw
        else os.path.join(tempfile.gettempdir(), "tern-anki-plugin-data")
    )
    return os.path.abspath(os.path.join(base, "anki-media"))


def _inside(path: str, root: str) -> bool:
    try:
        return os.path.commonpath([path, root]) == root
    except ValueError:
        return False


def _write_cache_file(dest: str, data: bytes) -> None:
    folder = os.path.dirname(dest)
    os.makedirs(folder, exist_ok=True)
    if os.path.isfile(dest) and not os.path.islink(dest):
        return
    fd, tmp = tempfile.mkstemp(prefix=".tern-", dir=folder)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp, dest)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _safe_filename(name: str) -> str:
    base = os.path.basename(name)
    stem, ext = os.path.splitext(base)
    ext = ext.lower()
    if not re.fullmatch(r"\.[a-z0-9]{1,10}", ext or ""):
        ext = ""
    stem = re.sub(r"[^A-Za-z0-9_-]+", "_", stem).strip("._-")[:60] or "image"
    return stem + ext


def _valid_media_name(name: str) -> bool:
    return (
        bool(name)
        and name not in (".", "..")
        and "\x00" not in name
        and "/" not in name
        and "\\" not in name
        and os.path.basename(name) == name
        and not os.path.isabs(name)
    )


# Small text helpers


def _as_int(value: object, default: int = 0) -> int:
    try:
        return int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError, OverflowError):
        return default


def _md_escape(text: str) -> str:
    text = text.replace("<", "&lt;").replace(">", "&gt;")
    text = re.sub(r"&(?=#?\w+;)", "&amp;", text)
    return text.replace("](", "]\\(").replace("![", "!\\[")


def _md_alt(alt: str) -> str:
    return _md_escape(re.sub(r"[\[\]\r\n]+", " ", alt or "").strip())


def _md_image(alt: str, path: str) -> str:
    if re.search(r"[\s()<>]", path):
        path = "<" + path.replace("<", "%3C").replace(">", "%3E") + ">"
    return f"![{alt}]({path})"


# Import side: HTML -> Markdown


class _HtmlToMarkdown(HTMLParser):
    SKIP = frozenset(
        {
            "script",
            "style",
            "noscript",
            "iframe",
            "object",
            "svg",
            "canvas",
            "audio",
            "video",
            "template",
            "head",
            "title",
        }
    )
    BLOCKS = frozenset(
        {
            "p",
            "div",
            "section",
            "article",
            "header",
            "footer",
            "main",
            "aside",
            "nav",
            "tr",
            "table",
            "ul",
            "ol",
            "blockquote",
            "pre",
        }
    )

    def __init__(self, image_resolver):
        super().__init__(convert_charrefs=True)
        self.image_resolver = image_resolver
        self.parts: list[str] = []
        self.skip = 0
        self.pre = 0
        self.marks: list[tuple[str, str]] = []

    def handle_starttag(self, tag, attrs):
        tag = tag.lower()
        if tag in self.SKIP:
            self.skip += 1
            return
        if self.skip:
            return
        if tag == "br":
            self.parts.append("\n")
        elif tag == "img":
            values = {key.lower(): (value or "") for key, value in attrs}
            rendered = self.image_resolver(values.get("src", ""), values.get("alt", ""))
            if rendered:
                self.parts.append(rendered)
            else:
                alt = _md_alt(values.get("alt", ""))
                if alt:
                    self.parts.append(alt)
        elif tag == "hr":
            self.parts.append("\n---\n")
        elif tag == "li":
            self.parts.append("\n- ")
        elif tag in self.BLOCKS:
            self.parts.append("\n")
            if tag == "pre":
                self.pre += 1
        elif tag in ("b", "strong"):
            self.parts.append("**")
            self.marks.append((tag, "**"))
        elif tag in ("i", "em"):
            self.parts.append("*")
            self.marks.append((tag, "*"))
        elif tag == "code":
            self.parts.append("`")
            self.marks.append((tag, "`"))

    def handle_startendtag(self, tag, attrs):
        tag = tag.lower()
        if tag in self.SKIP:
            return
        self.handle_starttag(tag, attrs)
        if tag not in ("br", "img", "hr"):
            self.handle_endtag(tag)

    def handle_endtag(self, tag):
        tag = tag.lower()
        if tag in self.SKIP:
            if self.skip:
                self.skip -= 1
            return
        if self.skip:
            return
        if tag in self.BLOCKS:
            self.parts.append("\n")
            if tag == "pre" and self.pre:
                self.pre -= 1
        elif tag in ("b", "strong", "i", "em", "code"):
            for index in range(len(self.marks) - 1, -1, -1):
                if self.marks[index][0] == tag:
                    marker = self.marks[index][1]
                    del self.marks[index]
                    self.parts.append(marker)
                    break

    def handle_data(self, data):
        if self.skip or not data:
            return
        if self.pre:
            text = data.replace("\r\n", "\n").replace("\r", "\n")
        else:
            text = re.sub(r"\s+", " ", data.replace("\xa0", " "))
            if not text:
                return
        self.parts.append(_md_escape(text))


def html_to_markdown(source: str, image_resolver) -> str:
    parser = _HtmlToMarkdown(image_resolver)
    parser.feed(source or "")
    parser.close()
    result = "".join(parser.parts).replace("\r\n", "\n").replace("\r", "\n")
    result = re.sub(r" *\n *", "\n", result)
    result = re.sub(r"\n{3,}", "\n\n", result)
    result = re.sub(r"[ \t]{2,}", " ", result)
    return result.strip()


def _package_image_resolver(media_dir: str, cache_root: str):
    media_real = os.path.realpath(media_dir)
    memo: dict[str, str] = {}

    def resolve(src: str, alt: str) -> str:
        fallback = _md_alt(alt)
        raw = (src or "").strip()
        if not raw:
            return fallback
        if raw.startswith("<") and raw.endswith(">"):
            raw = raw[1:-1].strip()
        if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", raw):
            return fallback
        raw = raw.split("?", 1)[0].split("#", 1)[0]
        candidates = [raw]
        decoded = urllib.parse.unquote(raw)
        if decoded != raw:
            candidates.append(decoded)
        for candidate in candidates:
            if not _valid_media_name(candidate):
                continue
            real = os.path.realpath(os.path.join(media_dir, candidate))
            if not _inside(real, media_real) or not os.path.isfile(real):
                continue
            if real in memo:
                cached = memo[real]
                if cached:
                    return _md_image(fallback, cached)
                continue
            with open(real, "rb") as handle:
                data = handle.read()
            digest = hashlib.sha256(data).hexdigest()
            dest = os.path.join(
                cache_root,
                digest[:2],
                f"{digest[:16]}-{_safe_filename(urllib.parse.unquote(candidate))}",
            )
            _write_cache_file(dest, data)
            memo[real] = dest
            return _md_image(fallback, dest)
        return fallback

    return resolve


# Schedules


def _day_number_to_epoch(col, day_number: int) -> int:
    today = int(col.sched.today)
    target = dt.date.today() + dt.timedelta(days=int(day_number) - today)
    return int(time.mktime((target.year, target.month, target.day, 0, 0, 0, 0, 0, -1)))


def _epoch_to_day_number(col, epoch: int) -> int:
    today = int(col.sched.today)
    if epoch <= 0:
        return today
    target = dt.date.fromtimestamp(float(epoch))
    return int(today + (target - dt.date.today()).days)


def _schedule_from_card(col, card, conf_cache: dict) -> dict:
    did = card.odid or card.did
    conf = conf_cache.get(did)
    if conf is None:
        conf = col.decks.config_dict_for_deck_id(did)
        conf_cache[did] = conf
    new_steps = conf.get("new", {}).get("delays") or [1, 10]
    lapse_steps = conf.get("lapse", {}).get("delays") or [10]
    ctype = _as_int(card.type, 0)
    queue = _as_int(card.queue, 0)
    phase = {0: "new", 1: "learning", 2: "review", 3: "relearning"}.get(ctype, "new")
    raw_due = card.odue if (card.odid and card.odue) else card.due
    raw_due = _as_int(raw_due, 0)
    if phase == "new":
        due = 0
    elif phase == "review" or queue == 3 or raw_due <= 1_000_000_000:
        due = _day_number_to_epoch(col, raw_due)
    else:
        due = raw_due
    factor = _as_int(card.factor, 0)
    ease = max(130, round(factor / 10.0)) if factor > 0 else 250
    left = max(0, _as_int(card.left, 0))
    if phase == "learning":
        total = max(1, len(new_steps))
        step = max(0, min(total - 1, total - (left if left > 0 else 1)))
    elif phase == "relearning":
        total = max(1, len(lapse_steps))
        step = max(0, min(total - 1, total - (left if left > 0 else 1)))
    else:
        step = 0
    return {
        "phase": phase,
        "due": due,
        "interval": max(0, _as_int(card.ivl, 0)),
        "ease": ease,
        "step": step,
        "reps": max(0, _as_int(card.reps, 0)),
        "lapses": max(0, _as_int(card.lapses, 0)),
    }


def _apply_schedule(col, card, schedule: dict, position: int, deck_id: int) -> None:
    phase = str(schedule.get("phase") or "new").strip().lower()
    reps = max(0, _as_int(schedule.get("reps"), 0))
    lapses = max(0, _as_int(schedule.get("lapses"), 0))
    ease = _as_int(schedule.get("ease"), 250)
    if ease <= 0:
        ease = 250
    ease = max(130, ease)
    factor = ease * 10
    interval = max(0, _as_int(schedule.get("interval"), 0))
    due = _as_int(schedule.get("due"), 0)
    step = max(0, _as_int(schedule.get("step"), 0))
    conf = col.decks.config_dict_for_deck_id(deck_id)
    new_total = max(1, len(conf.get("new", {}).get("delays") or [1, 10]))
    lapse_total = max(1, len(conf.get("lapse", {}).get("delays") or [10]))
    card.type = 0
    card.queue = 0
    card.due = position
    card.ivl = 0
    card.factor = 0
    card.left = 0
    card.reps = reps
    card.lapses = lapses
    card.odid = 0
    card.odue = 0
    if phase == "new":
        pass
    elif phase == "learning":
        card.type = 1
        card.queue = 1
        card.due = due if due > 0 else int(time.time())
        card.factor = factor
        card.left = max(1, new_total - min(step, new_total - 1))
    elif phase == "relearning":
        card.type = 3
        card.queue = 1
        card.due = due if due > 0 else int(time.time())
        card.ivl = max(1, interval)
        card.factor = factor
        card.left = max(1, lapse_total - min(step, lapse_total - 1))
    elif phase == "review":
        card.type = 2
        card.queue = 2
        card.due = _epoch_to_day_number(col, due)
        card.ivl = max(1, interval)
        card.factor = factor
    else:
        raise ValueError(f"Invalid schedule phase: {phase}")
    col.update_card(card)


# Export side: Markdown -> Anki HTML


def _inline_html(text: str) -> str:
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    result = html.escape(text, quote=False)
    result = re.sub(r"`([^`\n]+)`", r"<code>\1</code>", result)
    result = re.sub(r"\*\*([^*\n]+)\*\*", r"<b>\1</b>", result)
    result = re.sub(r"__([^_\n]+)__", r"<b>\1</b>", result)
    result = re.sub(r"(?<!\*)\*([^*\n]+)\*(?!\*)", r"<i>\1</i>", result)
    result = re.sub(r"(?<!\w)_([^_\n]+)_(?!\w)", r"<i>\1</i>", result)
    return result.replace("\n", "<br>")


def markdown_to_html(source: str, resolve_image) -> str:
    out: list[str] = []
    position = 0
    for match in IMAGE_RE.finditer(source):
        out.append(_inline_html(source[position : match.start()]))
        if match.group(1) is not None:
            alt = match.group(1)
            target = match.group(2) or match.group(3) or ""
        else:
            target = match.group(4) or match.group(5) or match.group(6) or ""
            alt_match = ALT_ATTR_RE.search(match.group(0))
            alt = ""
            if alt_match:
                alt = (
                    alt_match.group(1) or alt_match.group(2) or alt_match.group(3) or ""
                )
        stored = resolve_image(target, alt)
        if stored:
            out.append(f'<img src="{html.escape(stored, quote=True)}">')
        elif alt.strip():
            out.append(html.escape(alt.strip()))
        position = match.end()
    out.append(_inline_html(source[position:]))
    result = "".join(out)
    return re.sub(r"^(?:<br>)+|(?:<br>)+$", "", result)


def _resolve_image_file(target: str, base: str, roots: list[str]) -> str | None:
    raw = (target or "").strip()
    if raw.startswith("<") and raw.endswith(">"):
        raw = raw[1:-1].strip()
    if not raw:
        return None
    if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*://", raw) or raw.lower().startswith(
        ("data:", "file:", "javascript:")
    ):
        return None
    candidates = [raw]
    decoded = urllib.parse.unquote(raw)
    if decoded != raw:
        candidates.append(decoded)
    for candidate in candidates:
        value = os.path.expanduser(candidate)
        if not os.path.isabs(value):
            value = os.path.join(base, value)
        real = os.path.realpath(os.path.abspath(value))
        if not any(_inside(real, root) for root in roots):
            continue
        if not os.path.isfile(real):
            continue
        if os.path.splitext(real)[1].lower() not in IMAGE_EXTS:
            continue
        return real
    return None


def _export_image_resolver(col, base: str, roots: list[str], cache: dict[str, str]):
    def resolve(target: str, alt: str) -> str | None:
        path = _resolve_image_file(target, base, roots)
        if not path:
            return None
        stored = cache.get(path)
        if stored is None:
            stored = col.media.add_file(path)
            cache[path] = stored
        return stored

    return resolve


def _anki_deck_name(deck: object) -> str:
    name = str(deck or "").strip()
    if not name:
        return "Default"
    parts = [part.strip() for part in re.split(r"::|/", name) if part.strip()]
    if not parts:
        return "Default"
    parts = [re.sub(r"[\x00-\x1f]", " ", part).strip() for part in parts]
    parts = [part for part in parts if part]
    return "::".join(parts) if parts else "Default"


# Operations


def package_cards(path: str) -> list[dict]:
    package = _resolve_path(path)
    if not os.path.isfile(package):
        raise ValueError(f"Package not found: {package}")
    cache_root = _media_cache_root()
    with tempfile.TemporaryDirectory(prefix="tern-anki-") as workdir:
        col = Collection(os.path.join(workdir, "collection.anki2"))
        try:
            col.import_anki_package(
                ImportAnkiPackageRequest(
                    package_path=package,
                    options=ImportAnkiPackageOptions(
                        merge_notetypes=True,
                        with_scheduling=True,
                        with_deck_configs=True,
                    ),
                )
            )
            resolver = _package_image_resolver(col.media.dir(), cache_root)
            conf_cache: dict = {}
            used_ids: set[int] = set()
            cards: list[dict] = []
            for cid in sorted(col.find_cards("")):
                card = col.get_card(cid)
                note = card.note()
                output = card.render_output()
                front = html_to_markdown(output.question_text, resolver)
                answer = output.answer_text
                match = ANSWER_HR_RE.search(answer)
                if match:
                    answer = answer[match.end() :]
                back = html_to_markdown(answer, resolver)
                key = f"{note.guid or note.id}:{int(card.ord)}"
                card_id = int(hashlib.sha256(key.encode("utf-8")).hexdigest()[:12], 16)
                card_id = (card_id & ((1 << 53) - 1)) or 1
                while card_id in used_ids:
                    card_id = (card_id % ((1 << 53) - 1)) + 1
                used_ids.add(card_id)
                deck = col.decks.name_if_exists(card.odid or card.did) or "Default"
                cards.append(
                    {
                        "id": card_id,
                        "deck": deck,
                        "front": front,
                        "back": back,
                        "schedule": _schedule_from_card(col, card, conf_cache),
                        "source": package,
                        "origin": {"kind": "anki", "key": key},
                    }
                )
            return cards
        finally:
            col.close()


def _publish_new_file(source: str, target: str) -> None:
    try:
        os.link(source, target)
        return
    except FileExistsError:
        raise ValueError("Export file already exists; choose a new file") from None
    except OSError:
        pass
    try:
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError:
        raise ValueError("Export file already exists; choose a new file") from None
    try:
        with os.fdopen(fd, "wb") as out, open(source, "rb") as inp:
            shutil.copyfileobj(inp, out, 1024 * 1024)
    except BaseException:
        try:
            os.unlink(target)
        except OSError:
            pass
        raise


def export_package(path: str, cwd: str | None, cards: list) -> int:
    target = _resolve_path(path, cwd)
    parent = os.path.dirname(target) or "."
    if not os.path.isdir(parent):
        raise ValueError(f"Export folder not found: {parent}")
    if os.path.lexists(target):
        raise ValueError("Export file already exists; choose a new file")
    if not isinstance(cards, list):
        raise TypeError("cards must be an array")
    workdir = tempfile.mkdtemp(prefix=".tern-export-", dir=parent)
    col = None
    try:
        col = Collection(os.path.join(workdir, "collection.anki2"))
        basic = col.models.by_name("Basic")
        if basic is None:
            raise RuntimeError("Anki Basic note type is unavailable")
        cache_root = os.path.realpath(_media_cache_root())
        media_cache: dict[str, str] = {}
        default_cwd = (
            os.path.expanduser(cwd.strip())
            if isinstance(cwd, str) and cwd.strip()
            else os.getcwd()
        )
        for position, item in enumerate(cards, 1):
            if not isinstance(item, dict):
                raise TypeError("Each card must be an object")
            front = item.get("front")
            back = item.get("back")
            if not isinstance(front, str) or not isinstance(back, str):
                raise TypeError("Each card needs string front and back")
            deck = _anki_deck_name(item.get("deck"))
            schedule = item.get("schedule")
            if schedule is None:
                schedule = {}
            if not isinstance(schedule, dict):
                raise TypeError("Each card schedule must be an object")
            source = item.get("source")
            if not isinstance(source, str) or not source.strip():
                source = None
            base = default_cwd
            roots = [cache_root]
            if source is not None:
                source_path = _resolve_path(source, cwd)
                base = (
                    source_path
                    if os.path.isdir(source_path)
                    else os.path.dirname(source_path)
                )
                origin = item.get("origin")
                is_anki = isinstance(origin, dict) and origin.get("kind") == "anki"
                if not is_anki:
                    roots.append(os.path.realpath(base))
            resolver = _export_image_resolver(col, base, roots, media_cache)
            front_html = markdown_to_html(front, resolver)
            back_html = markdown_to_html(back, resolver)
            deck_id = col.decks.id(deck)
            note = col.new_note(basic)
            note["Front"] = front_html
            note["Back"] = back_html
            col.add_note(note, deck_id)
            card_ids = col.card_ids_of_note(note.id)
            if not card_ids:
                raise RuntimeError("Anki did not create a card for the note")
            card = col.get_card(card_ids[0])
            _apply_schedule(col, card, schedule, position, deck_id)
        out_tmp = os.path.join(workdir, "export.apkg")
        exported = col.export_anki_package(
            out_path=out_tmp,
            options=ExportAnkiPackageOptions(
                with_scheduling=True,
                with_deck_configs=True,
                with_media=True,
                legacy=True,
            ),
            limit=None,
        )
        count = int(exported)
        col.close()
        col = None
        _publish_new_file(out_tmp, target)
        return count
    finally:
        try:
            if col is not None:
                col.close()
        finally:
            shutil.rmtree(workdir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    real_stdout = sys.stdout
    try:
        if len(args) != 1 or args[0] not in ("package", "export"):
            raise ValueError("Usage: anki_package.py package|export")
        raw = sys.stdin.read()
        try:
            params = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError as exc:
            raise ValueError(f"Invalid JSON input: {exc.msg}") from None
        if not isinstance(params, dict):
            raise TypeError("JSON input must be an object")
        op = args[0]
        path = params.get("path")
        if not isinstance(path, str) or not path.strip():
            raise ValueError("Missing path")
        with contextlib.redirect_stdout(sys.stderr):
            if op == "package":
                result = {"cards": package_cards(path)}
            else:
                cwd = params.get("cwd")
                if cwd is not None and not isinstance(cwd, str):
                    raise ValueError("cwd must be a string")
                cards = params.get("cards")
                if not isinstance(cards, list):
                    raise ValueError("cards must be an array")
                result = {"count": export_package(path, cwd, cards)}
        payload = json.dumps(result, ensure_ascii=False, separators=(",", ":"))
        if len(payload.encode("utf-8")) >= MAX_STDOUT_BYTES:
            raise ValueError("Output exceeds 16 MiB")
        real_stdout.write(payload + "\n")
        real_stdout.flush()
        return 0
    except (
        ValueError,
        TypeError,
        OverflowError,
        OSError,
        RuntimeError,
        AnkiException,
    ) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
