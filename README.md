# ✏️ Cider

> A native CLI for Apple apps. Notes, Reminders, iMessage, and Passwords — all from your terminal.

**Cider** is a fast, native command-line interface for Apple apps on macOS. It uses Apple's internal CRDT engine to edit Notes — meaning images, attachments, tables, checklists, and drawings stay exactly where you put them. All writes sync to iCloud automatically via the same notification path Notes.app uses.

## The Problem

Every existing Notes CLI uses AppleScript's `set body` to edit notes. This **destroys all images and attachments**. The [memo](https://github.com/antoniorodr/memo) CLI even warns you about it:

> ⚠️ Be careful when using --edit and --move flags with notes that include images/attachments.

Cider doesn't have that problem.

## Requirements

- **macOS 12+ (Monterey or later)** — required for the `NotesShared.framework` APIs used
- **Full Disk Access** — needed to open `~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`
- **iCloud Notes** enabled — Cider reads and writes the iCloud-backed Notes store
- **Clang** (Xcode Command Line Tools) — only needed if building from source
- **No other dependencies** — no Python, no Homebrew, no pip, no gems

Grant Full Disk Access: **System Settings → Privacy & Security → Full Disk Access → add your terminal app**, then restart your terminal.

## Install

### Quick install (recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/A-dub/cider/master/scripts/install.sh | bash
```

Downloads the latest release binary for your architecture and installs to `/usr/local/bin`.

### Download manually

Grab the latest binary from [Releases](https://github.com/A-dub/cider/releases/latest):

```bash
# Apple Silicon
curl -fsSL -o cider https://github.com/A-dub/cider/releases/latest/download/cider-arm64

# Intel
curl -fsSL -o cider https://github.com/A-dub/cider/releases/latest/download/cider-x86_64

chmod +x cider && sudo mv cider /usr/local/bin/
```

### Build from source

```bash
git clone https://github.com/A-dub/cider
cd cider
make && sudo make install
```

The Makefile links against `Foundation`, `CoreData`, and `Security` — all ship with macOS. Compiles in under a second.

## Usage

### Notes

#### Listing and reading

```bash
# List all notes
cider notes list
cider notes list --folder Work

# Filter, sort, date range
cider notes list --folder Work --sort title
cider notes list --after 2026-01-01 --before 2026-04-01
cider notes list --pinned
cider notes list --tag "#project"

# View a note
cider notes show 3
cider notes show 3 --json

# Full metadata (tags, links, tables, checklist, attachments, participants)
cider notes inspect 3
cider notes inspect 3 --json

# List all folders
cider notes folders
cider notes folders --json

# Search
cider notes search "meeting"
cider notes search "meeting" --folder Work
cider notes search "^TODO" --regex
cider notes search "budget" --title-only
cider notes search "budget" --body-only
cider notes search "q3" --after 2026-01-01 --tag "#work"
cider notes search "query" --json
```

#### Creating and editing

```bash
# Add a note (opens $EDITOR)
cider notes add --folder Work

# Add from stdin
echo "Quick thought" | cider notes add --folder Notes

# Edit (opens $EDITOR — attachments, images, tables all preserved)
cider notes edit 3

# Edit from stdin
echo "new content" | cider notes edit 3

# Find & replace (scriptable, no editor)
cider notes replace 3 --find "old text" --replace "new text"
cider notes replace 3 --find "\bTODO\b" --replace "DONE" --regex
cider notes replace 3 --find "Apple" --replace "apple" -i

# Replace across all notes in a folder
cider notes replace --all --find "old" --replace "new" --folder Work
cider notes replace --all --find "old" --replace "new" --dry-run

# Append / prepend (pipe-friendly)
echo "New line" | cider notes append 3
echo "Intro line" | cider notes prepend 3
printf "no trailing newline" | cider notes append 3 --no-newline

# Delete
cider notes delete 3

# Move to a folder
cider notes move 3 Archive
```

#### Rich text formatting

All formatting applies to occurrences of a search string within the note. Character styles (bold, italic, etc.) target the matched text range. Paragraph styles (heading, body, mono) apply to the full paragraph containing the match.

```bash
# Paragraph styles
cider notes format 3 --heading 1 "Introduction"   # Heading (H1)
cider notes format 3 --heading 2 "Overview"        # Subheading (H2)
cider notes format 3 --body "Introduction"         # Body text
cider notes format 3 --mono "$ curl"               # Monospaced

# Character styles
cider notes format 3 --bold "important phrase"
cider notes format 3 --italic "emphasis"
cider notes format 3 --bold-italic "very important"
cider notes format 3 --underline "key term"
cider notes format 3 --strikethrough "deleted text"

# Remove all character formatting from a range
cider notes format 3 --clear "phrase"

# Limit to a specific folder
cider notes format 3 --folder Work --bold "deadline"
```

Internally: paragraph styles use `ICTTParagraphStyle` (style numbers: 1=H1, 2=H2, 3=Body, 4=Mono, 103=Checklist). Character styles use CRDT attributes: `TTHints` (bitmask: 1=bold, 2=italic), `TTUnderline`, `TTStrikethrough`. Attributes are merged per character run — existing formatting on other attributes is never clobbered.

#### Checklists

```bash
# Show checklist items
cider notes checklist 3
cider notes checklist 3 --summary
cider notes checklist 3 --json

# Add a checklist item
cider notes checklist 3 --add "Buy groceries"

# Check / uncheck by item number
cider notes check 3 2
cider notes uncheck 3 2
```

#### Tables

```bash
# Show table data
cider notes table 3
cider notes table 3 --json
cider notes table 3 --csv
cider notes table 3 --headers
cider notes table 3 --row 1
cider notes table 3 --list          # list all tables with dimensions
cider notes table 3 --index 1       # second table (0-based)

# Add rows (pipe-delimited, --add-row can be repeated)
cider notes table 3 --add-row "Alice|Engineer|NYC"
cider notes table 3 --add-row "Bob|Designer|SF" --add-row "Carol|PM|Austin"
```

Table data lives in an `ICAttachment`'s own CloudKit record — separate from the note record. Both are synced independently.

#### Tags

```bash
# Add / remove a tag
cider notes tag 3 "#project"
cider notes untag 3 "#project"

# List all unique tags (across all notes)
cider notes tags
cider notes tags --counts
cider notes tags --json

# Remove orphaned tag entities
cider notes tags clean
```

#### Pin / unpin

```bash
cider notes pin 3
cider notes unpin 3
```

#### Attachments

```bash
# List attachments with position and UTI
cider notes attachments 3
cider notes attachments 3 --json

# Attach a file (appended to end of note)
cider notes attach 3 ~/Photos/vacation.jpg

# Attach at a specific character position
cider notes attach 3 ~/Photos/vacation.jpg --at 42

# Remove an attachment
cider notes detach 3 1
```

#### Links

```bash
# List outgoing links from a note
cider notes links 3
cider notes links 3 --json

# List notes that link to note 3
cider notes backlinks 3
cider notes backlinks 3 --json

# List all backlink relationships in the vault
cider notes backlinks --all

# Create a note link (inserts inline link attachment)
cider notes link 3 "Target Note Title"
```

#### Sharing

```bash
# Show sharing status of a note
cider notes share 3
cider notes share 3 --json

# List all shared (collaborative) notes
cider notes shared
cider notes shared --json
```

#### History and dates

```bash
# Show edit timeline with device and session attribution
cider notes history 3
cider notes history 3 --json
cider notes history 3 --raw
cider notes history 3 --blame

# Show modification and creation timestamps
cider notes getdate 3
cider notes getdate 3 --json

# Set modification date
cider notes setdate 3 2026-01-15
cider notes setdate 3 "2026-01-15T14:30:00"
cider notes setdate 3 2026-01-15 --dry-run
```

#### Live watch

```bash
# Stream note change events as they happen
cider notes watch
cider notes watch --folder Work
cider notes watch --interval 2
cider notes watch --json
```

#### Folders

```bash
# Create / rename / delete folders
cider notes folder create "Archive"
cider notes folder create "2026" --parent "Archive"
cider notes folder rename "Old Name" "New Name"
cider notes folder delete "Empty Folder"
```

#### Templates

```bash
cider notes templates              # list templates
cider notes templates show "Name"  # preview a template
cider notes templates add          # create new template ($EDITOR)
cider notes templates delete "Name"

# Create a note from a template
cider notes add --template "Meeting Notes" --folder Work
```

#### Export and debug

```bash
# Export all notes to HTML files
cider notes export ~/Desktop/notes-backup

# Dump raw CRDT attribute runs (for debugging formatting)
cider notes debug 3
```

#### Settings

Cider stores its settings as a special note in the Notes database.

```bash
cider settings                  # show all settings
cider settings get editor
cider settings set editor "nano"
cider settings set default_sort "title"
cider settings reset
```

### Reminders

```bash
cider rem list
cider rem add "Buy groceries"
cider rem add "Doctor" "March 15, 2026 9:00 AM"
cider rem edit 2 "Updated title"
cider rem complete 1
cider rem delete 2
```

### Sync (Notes ↔ Markdown)

```bash
# One sync cycle — auto-initializes (backup + export) on first run
cider sync run

# Continuous sync daemon
cider sync watch
cider sync watch --dir ~/my-notes --interval 5

# Manual backup of the Notes database
cider sync backup
```

Sync mirrors Apple Notes to local Markdown files with YAML frontmatter and extracts attachments. See [SYNC.md](docs/SYNC.md) for full documentation.

### iMessage

```bash
# List conversations
cider msg list
cider msg list --limit 20 --json

# Show messages in a conversation
cider msg show +14155551234
cider msg show "Group Chat Name" --limit 50
cider msg show +14155551234 --after 2026-01-01 --asc

# Search messages
cider msg search "flight confirmation"
cider msg search "meeting" --limit 100 --json

# Send a message
cider msg send +14155551234 "Hello"
cider msg send +14155551234 "Hello" --service SMS

# Send a file
cider msg attach +14155551234 ~/Documents/file.pdf

# React to a message
cider msg react +14155551234 0 heart

# Mark as read / unread
cider msg read +14155551234
cider msg unread +14155551234

# Edit or unsend a message (iMessage only)
cider msg edit <guid> "corrected text"
cider msg unsend <guid>

# Group chats
cider msg group new +1415... +1650... "Opening message"
cider msg group rename "chat-id" "New Name"
cider msg group add "chat-id" +14155559999
cider msg group leave "chat-id"

# Export conversation
cider msg export +14155551234 ~/Desktop/chat.json
cider msg export +14155551234 ~/Desktop/chat.txt --format text

# Message details
cider msg info +14155551234
cider msg count +14155551234
cider msg contacts
cider msg attachments +14155551234
```

### Passwords

```bash
# List saved passwords (requires CSV export from Settings → Passwords)
cider passwords list ~/passwords.csv
cider passwords search "github" ~/passwords.csv
cider passwords show 3 ~/passwords.csv

# Sync to Vaultwarden
cider passwords sync ~/passwords.csv
```

## How Editing Works

When you run `cider notes edit 3`:

1. Cider reads the note's CRDT string from the Notes database
2. Attachment markers (`U+FFFC`) become visible placeholders:
   ```
   My vacation photos

   %%ATTACHMENT_0_beach.jpg%%

   What a great trip!
   ```
3. Your `$EDITOR` opens with the text
4. You edit — leave placeholders intact
5. Cider computes the minimal diff and applies it via the CRDT API
6. Attachments stay in place. iCloud syncs automatically.

## CloudKit Sync

Every write operation calls `saveContext()`, which:

1. Writes to `NoteStore.sqlite` via `saveImmediately`
2. Posts `ICEditorExtensionDidSaveNotification` (Darwin notification) to Notes.app
3. Notes.app receives the notification, merges the change, and queues a CloudKit upload

That's it. No process injection, no kill/restart, no entitlement workarounds. The Darwin notification is the same mechanism Notes.app uses internally when any editor extension saves a change. All commands exit 0.

## Architecture

| Component | How |
|-----------|-----|
| **CRDT text editing** | `ICTTMergeableString` — `replaceCharactersInRange:withString:`, `setAttributes:range:` |
| **Paragraph formatting** | `ICTTParagraphStyle` with `setStyle:` (H1/H2/Body/Mono/Checklist) |
| **Character formatting** | CRDT attributes: `TTHints` (bold/italic bitmask), `TTUnderline`, `TTStrikethrough` |
| **List / view / search** | Core Data fetch via `ICNoteContext` |
| **Create** | Core Data insert + CRDT text + `saveNoteData` |
| **Delete** | AppleScript tombstone → `setMarkedForDeletion:YES` → `saveContext` |
| **CloudKit sync** | Darwin notification → Notes.app → CloudKit (no direct CKContainer access) |
| **Tables** | `ICTable` / `ICTableModel` — `insertRowAtIndex:`, `setAttributedString:columnIndex:rowIndex:` |
| **Checklists** | `ICTTParagraphStyle` style=103 + `ICTTTodo` for check state |
| **Attachments** | `addAttachmentWithFileURL:` + `U+FFFC` CRDT markers |
| **Links** | `ICInlineAttachment` type link + `U+FFFC` CRDT markers |
| **Tags** | `ICInlineAttachment` + `ICHashtag` entities + `U+FFFC` markers |
| **Folders** | `ICFolder` Core Data entity + `updateChangeCountWithReason:` |
| **Sync** | Bidirectional Notes ↔ Markdown with SHA-256 change detection |
| **iMessage** | Direct SQLite on `~/Library/Messages/chat.db` |
| **Reminders** | `NSAppleScript` (Reminders.app — only remaining AppleScript user) |
| **Settings** | Special ICNote in the Notes store |

## Private Framework Details

Cider loads `NotesShared.framework` at runtime via `dlopen()`. If the framework is unavailable (wrong macOS version, future Apple changes), Cider fails with a clear error.

Key classes:

| Class | Purpose |
|-------|---------|
| `ICNoteContext` | Opens the Notes Core Data store with CloudKit sync options |
| `ICNote` | Note entity — title, body, folder, cloudState |
| `ICNoteData` | Stores the serialized CRDT protobuf blob |
| `ICFolder` | Folder entity |
| `ICAttachment` | File attachment — has its own CloudKit record |
| `ICInlineAttachment` | Inline attachment — links, tags, checklist markers |
| `ICTTMergeableString` | CRDT attributed string — the core editing engine |
| `ICTTParagraphStyle` | Paragraph-level style (heading, body, mono, checklist) |
| `ICTTTodo` | Checklist item state (done/undone) |
| `ICTable` / `ICTableModel` | Table data structure |
| `ICCloudState` | Per-object CloudKit version tracking |
| `ICHashtag` | Tag entity |

All ObjC calls to private APIs use `objc_msgSend` directly to avoid link-time symbol resolution.

## Comparison

| Feature | [memo](https://github.com/antoniorodr/memo) | Cider |
|---------|---------------------------------------------|-------|
| List / view / search | ✅ | ✅ |
| Add notes | ✅ | ✅ |
| **Edit (attachments preserved)** | ❌ destroys attachments | ✅ CRDT-safe |
| Find & replace | ❌ | ✅ single note + all notes |
| Delete / move | ✅ | ✅ native |
| **Rich text formatting** | ❌ | ✅ bold, italic, heading, mono, underline, strikethrough |
| **Checklists** | ❌ | ✅ add, check, uncheck |
| **Tables** | ❌ | ✅ show + add rows |
| **Tags** | ❌ | ✅ add, remove, list |
| Pin / unpin | ❌ | ✅ |
| **Note links** | ❌ | ✅ create + traverse |
| Attachments | ❌ | ✅ attach + detach |
| **Sharing status** | ❌ | ✅ |
| **History / blame** | ❌ | ✅ CRDT edit timeline |
| **Date control** | ❌ | ✅ getdate + setdate |
| **Folders** | ❌ | ✅ create, rename, delete |
| **Templates** | ❌ | ✅ |
| Export | ✅ HTML+MD | ✅ HTML |
| Sync (Notes ↔ Markdown) | ❌ | ✅ |
| **iMessage** | ❌ | ✅ full read/write |
| **Passwords** | ❌ | ✅ CSV + Vaultwarden |
| JSON output | ❌ | ✅ `--json` everywhere |
| Pipe-friendly | ❌ | ✅ stdin + stdout |
| CloudKit sync | AppleScript | Darwin notification (same path as Notes.app) |
| Dependencies | Python, Click, mistune, html2text | **None** |
| Language | Python | Objective-C |

## Troubleshooting

**"Cannot access the Notes database"** — Cider needs Full Disk Access. Go to **System Settings → Privacy & Security → Full Disk Access** and add your terminal (Terminal.app, iTerm, Warp, Ghostty, etc.). Restart your terminal after granting access.

**"Failed to load NotesShared.framework"** — Unsupported macOS version or Apple changed the framework. Minimum supported version is macOS 12 (Monterey).

**"Not authorized to send Apple events"** — Reminders uses AppleScript. Go to **System Settings → Privacy & Security → Automation** and allow your terminal to control Reminders.

**Note edits not showing on other devices immediately** — iCloud sync is asynchronous. Changes are posted to Notes.app via Darwin notification, which queues a CloudKit upload. Propagation typically takes 5–30 seconds depending on network conditions.

## License

MIT

## Credits

- Inspired by [`memo`](https://github.com/antoniorodr/memo) by Antonio Rodriguez
- Built by reverse-engineering Apple's `NotesShared.framework` CRDT engine
