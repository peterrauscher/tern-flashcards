# Flashcards for Tern

![Flashcards for Tern](assets/banner.webp)

Review flashcards in a [Tern](https://stencil.so/tern) pane. Keep cards in Tern, edit Markdown notes in place, or study an Anki package. Decks and review dates stay with the source you choose.

![The Night Sky demo in Tern, with the Moon deck pinned and a review open beside it](assets/flashcards.png)

## Install

Run this in a terminal with Git installed:

```sh
tern plugin install github.com/peterrauscher/tern-flashcards
```

If you use a remote Tern session, run the command on both your computer and the remote host.

Open Tern’s command palette with `Cmd+K` on macOS or `Ctrl+Shift+P` on Windows and Linux. Choose **Open Flashcards**.

## Demo

Watch the Night Sky demo being imported and reviewed in Tern. The clip covers revealing an answer, rating a card, browsing the sample, and editing a card.

https://github.com/user-attachments/assets/253375b7-6a87-4f7b-b3b2-a0d2192cb006

Click **Add Night Sky demo** on the first screen to put [24 astronomy cards](demo/Night%20Sky.md) in your local library. If you already have local cards, open the `…` menu and choose **Add Night Sky demo**.

## Review a deck

Select a deck with the arrow keys or click its name. Press `Enter` to start. The review count includes new cards and cards due now.

Try to answer before you press `Space`. The time below each rating tells you when you will see the card again.

| Press | Choose | When |
| --- | --- | --- |
| `1` | Again | You missed the answer. |
| `2` | Hard | You got it right with effort. |
| `3` | Good | You remembered it. |
| `4` | Easy | You knew it immediately. |

Press `U` to undo your last rating or `Esc` to return to the deck list.

## Pin and sort decks

Select a deck and press `P` to pin it below **All decks**. Press `P` again to unpin it.

Open the sort menu beside **Decks**. It starts on **Name**. Choose **Last reviewed** for the decks you rated most recently in Tern, **Most ready** for the largest review queue, or **Most cards** for the largest deck.

Tern sorts pinned decks first, then the rest. It remembers your pins and sort choice separately for your local library and each linked folder or package.

## Make your own cards

Press `A` to add a card. Fill in **Front**, **Back**, and **Deck**. Type a new deck name to create one. Use `Tab` to move between fields, `Shift+Enter` for a new line, and `Enter` to save.

Press `B` to browse the selected deck. Use `/` to search both sides of a card, `Enter` to open it, or `D` to delete it after confirmation.

To copy cards into your local library, press `I` and paste Markdown or enter the path to a single `.md` file. For example:

```markdown
#flashcards/Moon

When does a full Moon rise?::Around sunset.
```

## Sync a folder or Obsidian vault

Folder sync needs `python3`. Press `S`, enter the folder path, and choose **Link**. For an Obsidian vault, link the vault root and tag notes with `#flashcards` or a deck name like `#flashcards/Moon`. In other folders, untagged notes use the filename as the deck name.

**Edits, deletions, and review dates go straight into your Markdown files.** Tern puts new cards in `Tern Flashcards.md`. The deck list checks for changes automatically. Press `F` to refresh it yourself.

Choose **Manage sync** and then **Unlink** to return to your local library. Your files stay in place.

## Study an Anki deck

Install [uv](https://docs.astral.sh/uv/getting-started/installation/) to open or export Anki packages. Press `S`, enter the path to a `.apkg` file, and choose **Link**. You can also put packages in a linked folder.

Tern saves your ratings locally and leaves the original package unchanged. You can preview these cards in **Browse**, but you cannot edit or delete them there.

To take your progress back to Anki, select a deck or **All decks**, press `X`, and enter a new `.apkg` path outside your linked folder. Tern exports Basic cards with your review progress. It does not copy the original Anki templates.

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| `Up` / `Down` | Select a deck or card. |
| `Enter` | Start a review or open the selected card. |
| `Space` | Reveal the answer. |
| `1` to `4` | Rate the card Again, Hard, Good, or Easy. |
| `Enter` after a session | Return to the deck list. |
| `U` | Undo the last rating. |
| `P` | Pin or unpin the selected deck. |
| `A` | Add a card. |
| `B` | Browse the selected deck. |
| `I` | Import Markdown into the local library. |
| `S` | Link a folder or Anki package. |
| `F` | Refresh the linked folder. |
| `X` | Export the selected deck to a new `.apkg` file. |
| `/` | Search cards in Browse. |
| `D` | Delete the selected card after confirmation. |
| `Esc` | Go back or close the current form. |

## Limits

- Tern links one folder or package at a time. **Unlink** to return to the local library before opening another source.
- Markdown sync needs `python3`. Anki import and export need `uv`.
- Reviews of Anki packages stay in Tern. Export a new package to move your progress to Anki.
- Exports contain Basic cards. Custom note types, templates, and cloze cards are not preserved in the export.
