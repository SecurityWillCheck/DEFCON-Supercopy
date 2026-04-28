# Supercopy

A macOS bulk USB copy tool, written for macOS Tahoe.

## Background

Supercopy was built ahead of DEF CON Singapore to load workshop materials,
slides, badges, and PDFs onto a stack of USB sticks for the village without
doing it by hand. Plug in five (or fifteen) drives, run one command, walk
away. The tool handles detection, parallel copying, metadata cleanup, and
ejection.

## What it does

- Detects every external USB volume mounted on your Mac.
- Copies all top-level folders and files from its own directory to each
  drive, in parallel.
- Wipes Apple metadata after copying (`.DS_Store`, `.Spotlight-V100`,
  `.fseventsd`, and friends).
- Plants marker files so macOS will not recreate Spotlight indexes on
  remount, on this Mac or on the recipient's.
- Ejects each drive on completion.
- Shows a live progress bar per drive.

## How to use it

1. Drop the folders and files you want to distribute alongside
   `supercopy.sh`.
2. Plug in your USB drives.
3. Run:

   ```
   ./supercopy.sh
   ```

4. Confirm at the prompt and walk away.

### Flags

| Flag            | Effect                                                                                          |
| --------------- | ----------------------------------------------------------------------------------------------- |
| `--dry-run`     | Show what would be copied without writing anything.                                             |
| `--no-eject`    | Leave drives mounted after copying.                                                             |
| `--use-mdutil`  | Disable Spotlight via `sudo mdutil` instead of planting marker files. Persists on your Mac only. |
| `--allow-root`  | Permit running under `sudo`. Off by default.                                                    |
| `-h`, `--help`  | Print usage.                                                                                    |

## Safety notes

- Only writes to volumes that report `Protocol: USB` and
  `Device Location: External` via `diskutil`. Internal disks and network
  mounts are skipped.
- A second safety check runs inside each parallel worker before any
  `rsync` call.
- `rsync` merges into existing files, so re-running is idempotent.
- Ctrl-C kills any in-flight copies cleanly.

## Bugs

Found a bug or have a suggestion? Please open an issue on this repository.

## Licence

See `LICENSE`.
