from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from anki.collection import (
    Collection,
    ExportAnkiPackageOptions,
    ImportAnkiPackageOptions,
    ImportAnkiPackageRequest,
)

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "anki_package.py"
PNG_BYTES = b"\x89PNG\r\n\x1a\n" + b"tern-anki-test-image"
IMG_RE = re.compile(r"!\[[^\]]*\]\((?:<([^>]+)>|(/[^)\s]+))\)")
HTML_IMG_RE = re.compile(r'<img[^>]+src="([^"]+)"', re.IGNORECASE)


def sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def run_cli(op: str, params: dict, env: dict) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(SCRIPT), op],
        input=json.dumps(params),
        text=True,
        capture_output=True,
        cwd=str(ROOT),
        env=env,
        check=False,
    )


def build_fixtures(folder: str) -> tuple[str, str, dict]:
    legacy_path = os.path.join(folder, "fixture-legacy.apkg")
    modern_path = os.path.join(folder, "fixture-modern.apkg")
    col = Collection(os.path.join(folder, "fixture.anki2"))
    try:
        basic = col.models.by_name("Basic")
        reversed_model = col.models.by_name("Basic (and reversed card)")
        cloze = col.models.by_name("Cloze")
        custom = col.models.new("Tern Custom")
        col.models.add_field(custom, col.models.new_field("Front"))
        col.models.add_field(custom, col.models.new_field("Back"))
        template = col.models.new_template("Card 1")
        template["qfmt"] = "Custom Q: {{Front}}"
        template["afmt"] = "{{FrontSide}}<hr id=answer>Custom A: {{Back}}"
        col.models.add_template(custom, template)
        col.models.add(custom)
        custom = col.models.by_name("Tern Custom")
        col.media.write_data("pic one.png", PNG_BYTES)
        today = int(col.sched.today)
        learn_due = int(time.time()) + 600
        relearn_due = int(time.time()) + 300

        note = col.new_note(basic)
        note["Front"] = "Review question"
        note["Back"] = "Review answer"
        did = col.decks.id("Parent::Child")
        col.add_note(note, did)
        card = col.get_card(col.card_ids_of_note(note.id)[0])
        card.type = 2
        card.queue = 2
        card.due = today + 3
        card.ivl = 7
        card.factor = 2350
        card.reps = 4
        card.lapses = 1
        col.update_card(card)

        note = col.new_note(reversed_model)
        note["Front"] = "Forward"
        note["Back"] = "Reverse"
        did = col.decks.id("Parent::Other")
        col.add_note(note, did)
        for cid in col.card_ids_of_note(note.id):
            card = col.get_card(cid)
            if card.ord == 0:
                card.type = 2
                card.queue = 2
                card.due = today + 1
                card.ivl = 3
                card.factor = 2500
                card.reps = 2
            else:
                card.type = 1
                card.queue = 1
                card.due = learn_due
                card.factor = 2500
                card.left = 1
                card.reps = 2
            col.update_card(card)

        note = col.new_note(cloze)
        note["Text"] = "The {{c1::capital}} of {{c2::France}} is Paris."
        note["Back Extra"] = "extra info"
        did = col.decks.id("ClozeDeck")
        col.add_note(note, did)
        for cid in col.card_ids_of_note(note.id):
            card = col.get_card(cid)
            if card.ord == 1:
                card.type = 3
                card.queue = 1
                card.due = relearn_due
                card.ivl = 2
                card.factor = 2300
                card.left = 1
                card.reps = 5
                card.lapses = 2
                col.update_card(card)

        note = col.new_note(custom)
        note["Front"] = 'Safe <script>alert("x")</script>text'
        note["Back"] = '<img src="pic one.png"> answer'
        did = col.decks.id("CustomDeck")
        col.add_note(note, did)

        note = col.new_note(basic)
        note["Front"] = '<img src="pic one.png">'
        note["Back"] = "Image answer"
        did = col.decks.id("Images")
        col.add_note(note, did)

        for legacy, path in ((True, legacy_path), (False, modern_path)):
            col.export_anki_package(
                out_path=path,
                options=ExportAnkiPackageOptions(
                    with_scheduling=True,
                    with_deck_configs=True,
                    with_media=True,
                    legacy=legacy,
                ),
                limit=None,
            )
    finally:
        col.close()
    expected = {
        "learn_due": learn_due,
        "relearn_due": relearn_due,
        "review_offset": 3,
        "reverse_review_offset": 1,
    }
    return legacy_path, modern_path, expected


class AnkiPackageTest(unittest.TestCase):
    def test_package_and_export_roundtrip(self):
        with tempfile.TemporaryDirectory() as td:
            cache = os.path.join(td, "Application Support", "Tern")
            env = os.environ.copy()
            env["TERN_PLUGIN_DATA"] = cache
            legacy_path, modern_path, expected = build_fixtures(td)
            legacy_hash = sha256(legacy_path)
            modern_hash = sha256(modern_path)

            proc = run_cli("package", {"path": legacy_path}, env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            cards = json.loads(proc.stdout)["cards"]
            self.assertEqual(len(cards), 7)
            self.assertEqual(sha256(legacy_path), legacy_hash)
            self.assertEqual(sha256(modern_path), modern_hash)

            by_deck: dict[str, list[dict]] = {}
            for card in cards:
                self.assertIsInstance(card["id"], int)
                self.assertGreater(card["id"], 0)
                self.assertEqual(card["source"], legacy_path)
                self.assertEqual(card["origin"]["kind"], "anki")
                self.assertTrue(card["origin"]["key"])
                self.assertEqual(
                    set(card["schedule"]),
                    {"phase", "due", "interval", "ease", "step", "reps", "lapses"},
                )
                self.assertNotIn("<script", card["front"].lower())
                self.assertNotIn("<script", card["back"].lower())
                self.assertNotIn("alert", card["front"])
                by_deck.setdefault(card["deck"], []).append(card)

            self.assertEqual(
                set(by_deck),
                {"Parent::Child", "Parent::Other", "ClozeDeck", "CustomDeck", "Images"},
            )
            review = by_deck["Parent::Child"][0]
            self.assertEqual(review["front"], "Review question")
            self.assertEqual(review["back"], "Review answer")
            self.assertEqual(review["schedule"]["phase"], "review")
            self.assertEqual(review["schedule"]["interval"], 7)
            self.assertEqual(review["schedule"]["ease"], 235)
            self.assertEqual(review["schedule"]["reps"], 4)
            self.assertEqual(review["schedule"]["lapses"], 1)
            self.assertEqual(
                dt.date.fromtimestamp(review["schedule"]["due"]),
                dt.date.today() + dt.timedelta(days=expected["review_offset"]),
            )

            reversed_cards = {c["front"]: c for c in by_deck["Parent::Other"]}
            self.assertEqual(set(reversed_cards), {"Forward", "Reverse"})
            self.assertEqual(reversed_cards["Forward"]["back"], "Reverse")
            self.assertEqual(reversed_cards["Reverse"]["back"], "Forward")
            self.assertEqual(reversed_cards["Forward"]["schedule"]["phase"], "review")
            self.assertEqual(reversed_cards["Forward"]["schedule"]["interval"], 3)
            self.assertEqual(reversed_cards["Reverse"]["schedule"]["phase"], "learning")
            self.assertEqual(reversed_cards["Reverse"]["schedule"]["step"], 1)
            self.assertEqual(
                reversed_cards["Reverse"]["schedule"]["due"], expected["learn_due"]
            )

            cloze_cards = {c["front"]: c for c in by_deck["ClozeDeck"]}
            self.assertIn("The [...] of France is Paris.", cloze_cards)
            self.assertIn("The capital of [...] is Paris.", cloze_cards)
            self.assertEqual(
                cloze_cards["The [...] of France is Paris."]["schedule"]["phase"], "new"
            )
            self.assertEqual(
                cloze_cards["The [...] of France is Paris."]["schedule"]["due"], 0
            )
            self.assertEqual(
                cloze_cards["The capital of [...] is Paris."]["back"],
                "The capital of France is Paris.\nextra info",
            )
            self.assertEqual(
                cloze_cards["The capital of [...] is Paris."]["schedule"]["phase"],
                "relearning",
            )
            self.assertEqual(
                cloze_cards["The capital of [...] is Paris."]["schedule"]["due"],
                expected["relearn_due"],
            )
            self.assertEqual(
                cloze_cards["The capital of [...] is Paris."]["schedule"]["interval"], 2
            )
            self.assertEqual(
                cloze_cards["The capital of [...] is Paris."]["schedule"]["ease"], 230
            )

            custom = by_deck["CustomDeck"][0]
            self.assertEqual(custom["front"], "Custom Q: Safe text")
            self.assertIn("Custom A: ![](", custom["back"])
            self.assertIn("](<", custom["back"])
            self.assertIn("answer", custom["back"])
            image_card = by_deck["Images"][0]
            self.assertIn("](<", image_card["front"])
            image_match = IMG_RE.search(image_card["front"])
            self.assertIsNotNone(image_match)
            cached = image_match.group(1) or image_match.group(2)
            self.assertTrue(os.path.isabs(cached))
            self.assertTrue(
                os.path.realpath(cached).startswith(os.path.realpath(cache))
            )
            with open(cached, "rb") as handle:
                self.assertEqual(handle.read(), PNG_BYTES)

            second = run_cli("package", {"path": legacy_path}, env)
            self.assertEqual(second.returncode, 0, second.stderr)
            again = json.loads(second.stdout)["cards"]

            def fingerprint(items):
                return sorted(
                    (
                        c["id"],
                        c["deck"],
                        c["front"],
                        c["back"],
                        tuple(sorted(c["schedule"].items())),
                        c["origin"]["kind"],
                        c["origin"]["key"],
                    )
                    for c in items
                )

            self.assertEqual(fingerprint(again), fingerprint(cards))
            modern = run_cli("package", {"path": modern_path}, env)
            self.assertEqual(modern.returncode, 0, modern.stderr)
            modern_cards = json.loads(modern.stdout)["cards"]
            self.assertEqual(fingerprint(modern_cards), fingerprint(cards))

            note_dir = os.path.join(td, "notes")
            os.makedirs(note_dir)
            outside_image = os.path.join(td, "outside.png")
            with open(outside_image, "wb") as handle:
                handle.write(b"outside-secret")
            local_image = os.path.join(note_dir, "local pic.png")
            local_bytes = PNG_BYTES + b"-local"
            with open(local_image, "wb") as handle:
                handle.write(local_bytes)
            source_file = os.path.join(note_dir, "card.md")
            with open(source_file, "w", encoding="utf-8") as handle:
                handle.write("# Notes\n")
            due_date = dt.date.today() + dt.timedelta(days=2)
            markdown_card = {
                "id": 999999,
                "deck": "Science/Astronomy",
                "front": "**Bold** front\nwith ![local](<local pic.png>)\n![outside](../outside.png)",
                "back": "Back\nline two",
                "schedule": {
                    "phase": "review",
                    "due": int(
                        time.mktime(
                            (
                                due_date.year,
                                due_date.month,
                                due_date.day,
                                0,
                                0,
                                0,
                                0,
                                0,
                                -1,
                            )
                        )
                    ),
                    "interval": 2,
                    "ease": 250,
                    "step": 0,
                    "reps": 1,
                    "lapses": 0,
                },
                "source": source_file,
                "origin": {
                    "kind": "markdown",
                    "first": 1,
                    "last": 2,
                    "slot": 1,
                    "count": 1,
                    "format": "single",
                },
            }
            blocked_card = {
                "id": 1000001,
                "deck": "BlockedDeck",
                "front": f"![secret](<{local_image}>)",
                "back": "Blocked back",
                "schedule": {
                    "phase": "new",
                    "due": 0,
                    "interval": 0,
                    "ease": 250,
                    "step": 0,
                    "reps": 0,
                    "lapses": 0,
                },
                "source": legacy_path,
                "origin": {"kind": "anki", "key": "blocked:0"},
            }
            export_cards = cards + [markdown_card, blocked_card]
            out_dir = os.path.join(td, "out")
            os.makedirs(out_dir)
            target = os.path.join(out_dir, "export.apkg")
            proc = run_cli(
                "export",
                {"path": target, "cwd": td, "cards": export_cards},
                env,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(json.loads(proc.stdout)["count"], len(export_cards))
            self.assertTrue(os.path.isfile(target))
            exported_hash = sha256(target)
            repeat = run_cli(
                "export",
                {"path": target, "cwd": td, "cards": export_cards},
                env,
            )
            self.assertNotEqual(repeat.returncode, 0)
            self.assertEqual(repeat.stdout, "")
            self.assertIn("exists", repeat.stderr.lower())
            self.assertEqual(sha256(target), exported_hash)
            self.assertEqual(sha256(legacy_path), legacy_hash)
            self.assertEqual(sha256(modern_path), modern_hash)

            col = Collection(os.path.join(td, "imported.anki2"))
            try:
                col.import_anki_package(
                    ImportAnkiPackageRequest(
                        package_path=target,
                        options=ImportAnkiPackageOptions(
                            merge_notetypes=True,
                            with_scheduling=True,
                            with_deck_configs=True,
                        ),
                    )
                )
                self.assertEqual(col.card_count(), len(export_cards))
                imported = {}
                for cid in col.find_cards(""):
                    card = col.get_card(cid)
                    note = card.note()
                    deck = col.decks.name(card.did)
                    imported.setdefault(deck, []).append((card, note))
                self.assertEqual(
                    set(imported),
                    {
                        "Parent::Child",
                        "Parent::Other",
                        "ClozeDeck",
                        "CustomDeck",
                        "Images",
                        "Science::Astronomy",
                        "BlockedDeck",
                    },
                )
                self.assert_card_state(
                    col,
                    imported["Parent::Child"][0],
                    "review",
                    7,
                    235,
                    4,
                    1,
                    expected["review_offset"],
                )
                other = {
                    note["Front"]: (card, note)
                    for card, note in imported["Parent::Other"]
                }
                self.assertIn("Forward", other)
                self.assertIn("Reverse", other)
                self.assert_card_state(
                    col,
                    other["Forward"],
                    "review",
                    3,
                    250,
                    2,
                    0,
                    expected["reverse_review_offset"],
                )
                learn_card = other["Reverse"][0]
                self.assertEqual((learn_card.type, learn_card.queue), (1, 1))
                self.assertEqual(learn_card.due, expected["learn_due"])
                self.assertEqual(learn_card.factor, 2500)
                self.assertEqual(learn_card.left, 1)
                self.assertEqual((learn_card.reps, learn_card.lapses), (2, 0))

                cloze_imported = {
                    note["Front"]: (card, note) for card, note in imported["ClozeDeck"]
                }
                self.assertIn("The [...] of France is Paris.", cloze_imported)
                self.assertIn("The capital of [...] is Paris.", cloze_imported)
                new_card, _ = cloze_imported["The [...] of France is Paris."]
                self.assertEqual((new_card.type, new_card.queue), (0, 0))
                relearn_card, relearn_note = cloze_imported[
                    "The capital of [...] is Paris."
                ]
                self.assertEqual((relearn_card.type, relearn_card.queue), (3, 1))
                self.assertEqual(relearn_card.due, expected["relearn_due"])
                self.assertEqual(relearn_card.ivl, 2)
                self.assertEqual(relearn_card.factor, 2300)
                self.assertEqual((relearn_card.reps, relearn_card.lapses), (5, 2))
                self.assertEqual(
                    relearn_note["Back"],
                    "The capital of France is Paris.<br>extra info",
                )

                custom_imported = imported["CustomDeck"][0][1]
                self.assertEqual(custom_imported["Front"], "Custom Q: Safe text")
                self.assertNotIn("script", custom_imported["Front"].lower())
                self.assertIn("Custom A: <img src=", custom_imported["Back"])
                custom_src = HTML_IMG_RE.search(custom_imported["Back"]).group(1)
                with open(os.path.join(col.media.dir(), custom_src), "rb") as handle:
                    self.assertEqual(handle.read(), PNG_BYTES)

                image_imported = imported["Images"][0][1]
                image_src = HTML_IMG_RE.search(image_imported["Front"]).group(1)
                with open(os.path.join(col.media.dir(), image_src), "rb") as handle:
                    self.assertEqual(handle.read(), PNG_BYTES)

                md_card, md_note = imported["Science::Astronomy"][0]
                self.assertIn("<b>Bold</b> front", md_note["Front"])
                self.assertIn("<br>with <img src=", md_note["Front"])
                self.assertEqual(md_note["Front"].count("<img"), 1)
                self.assertNotIn("outside.png", md_note["Front"])
                self.assertEqual(md_note["Back"], "Back<br>line two")
                md_src = HTML_IMG_RE.search(md_note["Front"]).group(1)
                with open(os.path.join(col.media.dir(), md_src), "rb") as handle:
                    self.assertEqual(handle.read(), local_bytes)
                self.assert_card_state(
                    col, (md_card, md_note), "review", 2, 250, 1, 0, 2
                )
                blocked_note = imported["BlockedDeck"][0][1]
                self.assertEqual(blocked_note["Front"], "secret")
                self.assertNotIn("<img", blocked_note["Front"])
                self.assertNotIn("outside.png", os.listdir(col.media.dir()))
            finally:
                col.close()

    def assert_card_state(
        self,
        col: Collection,
        pair: tuple,
        phase: str,
        interval: int,
        ease: int,
        reps: int,
        lapses: int,
        due_offset: int,
    ) -> None:
        card, _ = pair
        self.assertEqual((card.reps, card.lapses), (reps, lapses))
        if phase == "new":
            self.assertEqual((card.type, card.queue), (0, 0))
            return
        self.assertEqual((card.type, card.queue), (2, 2))
        self.assertEqual(card.ivl, interval)
        self.assertEqual(card.factor, ease * 10)
        expected_due = int(col.sched.today) + due_offset
        self.assertEqual(card.due, expected_due)

    def test_cli_errors_are_stderr_only(self):
        env = os.environ.copy()
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "bogus"],
            input="{}",
            text=True,
            capture_output=True,
            cwd=str(ROOT),
            env=env,
            check=False,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout, "")
        self.assertTrue(proc.stderr.strip())
        proc = run_cli("package", {"path": ""}, env)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(proc.stdout, "")
        self.assertTrue(proc.stderr.strip())


if __name__ == "__main__":
    unittest.main()
