# Omarchy Sync Mesh

`lfdm85.omarchy-sync-mesh` is an Omarchy bar widget that keeps portable Omarchy
configuration aligned across machines through a private Git repository. It
syncs plugins, themes, shortcuts, shell settings, supported application
profiles, terminal settings, hooks, and helper scripts.

## Install

```bash
omarchy plugin add https://github.com/LFDM-85/omarchy-sync-mesh.git --enable --yes
```

The widget is placed on the right side of the bar by default. Move it at any
time with Omarchy's bar controls.

```bash
omarchy bar move lfdm85.omarchy-sync-mesh --section left
```

## First use

Click the Sync Mesh icon and paste the URL of a **private** GitHub repository
that will contain your Omarchy profile. The plugin always asks for this URL;
it never assumes a repository.

**On the machine you want to copy (the source):** press **Send this machine**.
It sends everything portable (Hyprland, shell and bar, terminals, themes with
their wallpapers and videos, plugins, AI skills and agents, application lists)
to the repo, commits and uploads it. When it finishes, the Sync tab shows what
was sent, grouped by kind, and what was **left out and why** (a file over the
per-file limit, a symbolic link, the display layout, an item you chose to
ignore, Sync Mesh itself).

**On a new machine:** install the plugin, connect the same repo URL, then press
**Choose items**. The Choose tab is a catalogue of the repo: each plugin, each
theme (with its size and videos), each AI skill, agent and instruction file,
each changed shortcut, each terminal, Hyprland file and application list, with
its state (New, Update, Same, Changed here, Both changed). Tick what you want
and press **Apply to this machine**. Only the ticked items change; a
timestamped backup is written first and **Undo last apply** puts everything
back. Items that run code (plugins, hooks, scripts) are marked so you can
decide whether to trust them.

**Receive from repo** takes every safe item at once. On a machine that has
never synced it asks first.

The same catalogue works the other way: tick items and press **Send to repo** to
publish only those.

Display layout is machine-specific by default. It is only applied when you
pick it explicitly.

For the full setup, authentication and recovery walkthrough, see
[GETTING-STARTED.md](GETTING-STARTED.md). The app lists are captured, but
installing applications is a separate action in the panel (**Set up apps**).

## Big repos (themes with wallpapers and videos)

- The plugin keeps a **slim clone**: it downloads the current files but not old
  versions of every wallpaper (a git partial clone), and checking for updates
  only transfers commits and folder listings. An existing full clone is made
  slim on its next update.
- Size limits measure the **files**, not git history, and can be changed:
  per file 50 MiB (up to 95, GitHub refuses files over 100 MB), per apply or
  send 4 GiB, clone 8 GiB. When a limit is hit, the message names it and the
  panel offers **Raise limit**; from a terminal:
  `python3 ~/.config/omarchy/plugins/lfdm85.omarchy-sync-mesh/scripts/config_sync.py settings --set max_clone_mib=16384`.
- Downloads and uploads show progress (percent, MB, speed, elapsed time) and
  are stopped only when nothing arrives for 90 seconds, not after a fixed
  time. Then the panel says what happened and offers **Retry**.
- Leftovers of an interrupted download (`tmp_pack_*`, stale `*.lock`) are
  removed automatically and the freed space is shown.
- Only one Sync Mesh operation runs at a time; a second one says so instead of
  corrupting the first.

## From a terminal

Every panel action is a command of `scripts/config_sync.py` that prints JSON
(progress goes to stderr):

```bash
S=~/.config/omarchy/plugins/lfdm85.omarchy-sync-mesh/scripts/config_sync.py
python3 $S catalogue --text                 # what is in the repo, with item ids
python3 $S apply --explicit --item theme:tokyo-night --item plugin:alice.weather
python3 $S resync --side local              # Send this machine (with report)
python3 $S publish --explicit --files hypr/looknfeel.lua --dry-run
                                            # preview only: --dry-run never copies,
                                            # commits, pushes or records anything
python3 $S status                           # sync_state plus sync_reason, one
                                            # sentence on why it says that
python3 $S undo                             # undo the last apply
python3 $S settings                         # show limits; --set key=MiB to change
```

## What it syncs

- Hyprland shortcuts and portable configuration
- Omarchy shell settings, all user themes including images, hooks, extensions,
  and branding; the selected theme is applied when available
- Portable local plugins (excluding Sync Mesh itself)
- AI Markdown: top-level `.md` files and Markdown under `skills/`, `agents/`,
  `commands/`, `rules/` and `memories/` in `~/.claude`, `~/.codex`,
  `~/.agents`, `~/.gemini` and `~/.hermes`. These are stored under `ai/` in
  the profile and restored to their original directories.
- Terminal configuration and local helper scripts
- Installed application manifests for a new-machine bootstrap

Git credentials are handled by your existing SSH setup or Git credential
helper. The widget never requests or stores a GitHub password.

Markdown instructions can contain private information or secrets. Review the
profile before publishing; the plugin does not scan contents for secrets. Use a
private repository. Sessions, plans, non-Markdown AI settings, symlinks and
project-specific files outside the listed directories are not included. Files
over the per-file limit (50 MiB by default) are left out and listed in the
report after Send; see "Big repos" for the other limits.
Monitor layouts are excluded by default. Plugins and AI instructions can run
or direct code: only apply profiles you trust.

## Removal

```bash
omarchy plugin remove lfdm85.omarchy-sync-mesh --yes
```

Removal deletes only the installed widget and its Sync Mesh state. It does not
delete your configuration repository or any local configuration files.

## Development

```bash
omarchy plugin validate .
python3 -m unittest discover -s tests -q
```

This project builds on original work by Dmytro Gladkyi and remains available
under the MIT license. See [LICENSE](LICENSE).
