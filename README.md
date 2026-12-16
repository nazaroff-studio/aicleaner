<p align="center"><img src="docs/media/icon.png" alt="AICleaner icon" width="128" height="128"></p>

<p align="center"><img src="docs/media/clean-en.png" alt="AICleaner: the Cleanup screen sorting a Downloads folder into Archive, Review yourself, Keep and Protected" width="100%"></p>

# AICleaner

**A Mac cleaner with an archive instead of a trash can.**

AICleaner finds what takes space on your Mac and what you no longer use: old installers, unfinished downloads, duplicates, forgotten projects. It doesn't delete them. It moves them to an archive on an external disk, checks every byte of the copy, and only then removes the original. If you need something back, one click puts it where it was. Things are deleted for good only after they have sat unused in the archive for the whole retention period (90 days by default), and only when you confirm.

**[Download AICleaner](https://github.com/nazaroff-studio/aicleaner/releases/latest/download/AICleaner.dmg)** · macOS 13 or later · free, MIT · [Читать по-русски](README.ru.md)

## What it does

| | |
|---|---|
| **Cleanup** | Scans a folder (Downloads by default) and sorts everything into four groups: **Archive** (obvious leftovers: installers older than 30 days, unfinished downloads, screenshots, exact duplicates), **Review yourself** (unused for a long time, but might matter), **Keep** (used recently) and **Protected** (never touched). Only the obvious is ticked in advance. |
| **Disk Map** | Shows what takes space as a list and as bubbles: your home folder, the whole Mac, any disk or folder. It opens instantly from the last scan, rescans the largest folders first and stops at about 80% of the space, so you can start working while the small stuff is still being counted. |
| **Archive** | Batches by date, with search. Restore one file or a whole batch. Deletes for good only what has expired, after you confirm the list. |
| **Ask AI about a folder** | Right-click any folder: “What is this, when was it used, who uses it, what happens if I archive it?” The answer comes with the facts AICleaner collected on your Mac: open files, launch agents, the app that owns it, git status. |

## Why an archive and not the trash

A cleaner that deletes has to be right every time. AICleaner only has to be right eventually:

- **Copy, verify, then delete.** To another disk, every file is copied, flushed to the disk, then both the copy and the original are read back and compared by SHA-256. The original is removed only after a match is recorded. If the disk is unplugged or the power fails in the middle, the next launch sorts it out: a verified copy is never deleted, an unverified one only while the original is intact.
- **Links for the doubtful.** For things you're not sure about, a symbolic link stays at the old place (Terminal, IDEs and git keep working) and a Finder alias “name (archive)” next to it (Spotlight finds it; a double-click mounts the archive if needed). Anything opened through the link starts the 180-day clock again.
- **It learns from you.** Every restore makes similar files less likely to be suggested next time.

## What it never touches

iCloud files that aren't downloaded, cloud-only documents (Google Docs, Dropbox Paper and the like), photo and music libraries, Final Cut, Logic and Xcode projects, symbolic links, hidden files, anything written in the last three hours, and system folders. Inside a git repository it offers only data that git doesn't track, never your code.

## Archiving whole projects

Developers and AI coding agents create projects fast and leave them behind. AICleaner can move a whole git project to the archive, history, branches and uncommitted changes included. At the old place it leaves a small stub: `ARCHIVED.md`, `README.md`, `AGENTS.md` and `CLAUDE.md` that say where the project is and how to get it back, so a person or an agent who opens the folder knows at once. A list of all archived projects is kept in `~/Library/Application Support/AICleaner/archived-projects.md`.

A project is not moved while a program has a file open in it or a terminal works in it, while a launch agent or a shell profile refers to it, or while its worktrees live in other folders. Worktrees inside are locked with `git worktree lock` for the time in the archive and unlocked on restore.

## The archive disk

<p align="center"><img src="docs/media/transfer-en.png" alt="Moving to the archive: stages of the current object, six threads with their files, speed and time left" width="80%"></p>

- **Any disk.** On exFAT (most external SSDs) the archive lives inside an APFS disk image, which keeps permissions and attributes and doesn't waste a megabyte on each small file. The image attaches by itself when needed, also after the disk was pulled out and plugged back in.
- **One disk, several Macs.** Each Mac gets its own archive on a shared disk, named after the Mac and marked with a stable machine ID, so a renamed Mac still finds its archive and two Macs never mix theirs.
- **Threads where they help.** Copy and verification run on several threads. The number of threads adapts to the disk: one more while the speed still grows, one less when it falls, so a USB disk isn't flooded. Switch the progress view to **Detailed** to see every thread and the file it works on. **Stop** finishes the current object and starts no other.
- **Cloud folders** (Google Drive, Dropbox, OneDrive, iCloud Drive) work as a source and as an archive location; files that exist only in the cloud are never touched.

<p align="center"><img src="docs/media/map-en.png" alt="Disk Map: a list of the largest folders and the same as bubbles" width="100%"></p>

## AI advice, without sending your files

AI is optional. When it is on, AICleaner sends only metadata: names, `~`-relative paths, sizes, dates, how often something was opened, and what kind of files a folder holds. Never file contents. The AI can make a decision more careful; it can't send a protected item or a whole project to the archive on its own. It runs through the command-line tools you are already signed in to: **Codex CLI** (default) or **Claude Code**, trying each of your accounts in turn when one hits its limit; an Anthropic API key in the Keychain also works.

## Install

1. Download [AICleaner.dmg](https://github.com/nazaroff-studio/aicleaner/releases/latest/download/AICleaner.dmg), open it and drag AICleaner to Applications.
2. The app is not notarized by Apple yet, so the first launch is blocked. Open **System Settings → Privacy & Security** and click **Open Anyway** next to AICleaner (or run `xattr -dr com.apple.quarantine /Applications/AICleaner.app` in Terminal).
3. In AICleaner, open **Settings** and choose where the archive lives: an external disk or a folder.

The first scan of Downloads asks for access to that folder. Other folders may need Full Disk Access in System Settings → Privacy & Security.

The interface is in English or Russian, following the language of your Mac (or the one set for AICleaner in System Settings → General → Language & Region).

## Command line

The app carries the same engine as a command-line tool: `AICleaner.app/Contents/Resources/aiclean`.

```bash
aiclean setup --quarantine "/Volumes/MyDisk/Archive" --retention 90
aiclean scan                         # look only, changes nothing
aiclean scan --ai                    # with AI advice
aiclean quarantine --apply           # move what the rules mark for the archive
aiclean archive ~/Projects/old-thing --apply   # move a folder or a whole project
aiclean ask ~/Projects/old-thing "Who uses this?"
aiclean map                          # what takes space in your home folder
aiclean list                         # batches and what's in them
aiclean find invoice                 # search the archive
aiclean restore 2026-11-25_17-48-15 --all
aiclean purge --apply                # delete for good what has expired (asks first)
```

## Build from source

```bash
git clone https://github.com/nazaroff-studio/aicleaner.git && cd aicleaner
scripts/build-app.sh        # builds build/AICleaner.app
swift test                  # 126 tests, including archive and restore through temporary exFAT and APFS disk images
```

Swift 5.9, no dependencies.

## FAQ

**Does AICleaner delete files?**
Not right away. It moves them to an archive and deletes them for good only after the retention period, when you confirm the list.

**What if I need a file back?**
Open Archive, find it and click Restore. It goes back to its old place with its permissions, tags and dates. If something new now has that name, the restored one gets “(restored)” in its name; nothing is overwritten.

**Can I archive a project that an AI agent made and forgot?**
Yes. The project moves whole, with its git history; the stub at the old place tells people and agents where it went.

**Does it upload my files anywhere?**
No. The archive is on your disk. With AI advice on, only names, sizes and dates are sent to the AI tool you choose.

**Is it free?**
Yes, MIT licence.

## Licence

MIT. Made by [NAZAROFF.STUDIO](https://nazaroff.studio).
