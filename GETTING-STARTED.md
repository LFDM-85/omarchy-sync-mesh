# First-time setup

This walkthrough takes you from a fresh Omarchy machine to a **private** GitHub repo that holds your desktop config — shortcuts, bar layout, plugins, hooks, and terminal files — so the next machine can apply the same setup in one click.

You do this **once**. After that, the tray icon is Receive / Send.

---

## Why the repo must be private

The files this plugin syncs are yours, not a theme pack. They can include:

- personal keybindings and menu customizations
- helper scripts under `~/.local/bin` (scripts only; compiled programs and links are listed, not sent)
- automation hooks that run on boot or after updates
- hostnames, display names, and paths that identify you

A **public** GitHub repo is crawled, forked, and searchable. Keep the config repo **Private**. You can still clone it on every machine you own. Starting private is the safe default; you can open it later if you really want to.

This plugin’s own source (`omarchy-sync-mesh`) can stay public. That is not the same repo as your configs.

---

## What you will create

| Repo | Visibility | Purpose |
| --- | --- | --- |
| `omarchy-config` (your name is fine) | **Private** | Your Hyprland + Omarchy files |
| This plugin | Public is fine | The tray app that talks to that private repo |

An empty private repo is enough. You do **not** need to copy files by hand. The plugin seeds it from this machine.

---

## Step 1 — Create an empty private GitHub repo

1. Sign in to GitHub and open **[github.com/new](https://github.com/new)**.
2. **Repository name:** `omarchy-config` (or any name you will remember).
3. **Visibility:** click **Private**. Do not leave it on Public.
4. **Initialize this repository:** leave README, .gitignore, and license **unchecked**. Empty is ideal. A README-only repo also works.
5. Click **Create repository**.
6. Copy the clone URL from the next page:
   - HTTPS: `https://github.com/<you>/omarchy-config.git`
   - SSH: `git@github.com:<you>/omarchy-config.git`

Keep that URL. You will paste it into the plugin.

---

## Step 2 — Let this machine talk to GitHub (no password prompts)

The plugin never pops a username/password box. A prompt would freeze the status bar, so Git is told not to ask. Set up credentials **in a terminal first**.

**Easiest (HTTPS):**

```bash
gh auth login
```

Choose GitHub.com → HTTPS → login with a browser. That stores a token git can use.

**Or SSH:** generate a key, add it under GitHub → Settings → SSH and GPG keys, and use the `git@github.com:…` URL.

**Check it works:**

```bash
git ls-remote https://github.com/<you>/omarchy-config.git
```

An empty repo prints nothing and exits 0. An auth error means fix Step 2 before opening the panel.

---

## Step 3 — Install Omarchy Sync Mesh (if it is not already on the bar)

```bash
omarchy plugin add https://github.com/LFDM-85/omarchy-sync-mesh.git --enable --yes
```

You should see a cloud-sync icon on the right of the Omarchy bar. If it is missing:

```bash
omarchy plugin enable lfdm85.omarchy-sync-mesh --section right
omarchy-shell shell rescanPlugins
```

---

## Step 4 — Link the empty repo

1. Click the **cloud-sync** icon.
2. You will see a short starter: *create a private repo, then paste its URL*.
3. Optional: **Open GitHub** opens `github.com/new` if you skipped Step 1.
4. Paste the URL from Step 1 into the field.
5. Click **Connect repo**.

The plugin clones the repo, notices it is empty, and **does not apply anything yet**. The Choose tab lists **this machine**, item by item: that is what will be uploaded.

If clone fails with an authentication message, go back to Step 2.

---

## Step 5 — Review, then seed with Send this machine

This is the last “are you sure?” before your desktop layout lives on GitHub.

Open **Choose items** and expand the categories: Plugins (everything under `~/.config/omarchy/plugins/` except this plugin itself), Themes (with wallpapers and videos), AI skills and agents, Shortcuts, Hyprland, Shell and bar, Terminals, Applications.

**Display layout** (`hypr/monitors.lua`) stays on this machine. A second machine usually has different screens. Tick it in the catalogue only if you mean it.

When it looks right, click **Send this machine** on the Overview tab. Confirm. The plugin copies those files into the private repo, commits, and pushes, showing progress as it uploads. When it finishes, the Overview tab lists what was **sent** and what was **left out and why** (for example a video over the 50 MiB per-file limit, or a symbolic link).

Your GitHub repo should now contain `hypr/`, `omarchy/`, `plugins/`, and so on — still **private**.

---

## Step 6 — The next machine

On the new Omarchy machine:

1. Repeat Step 2 (GitHub auth) and Step 3 (install the plugin).
2. Click the icon, paste the **same** private repo URL, Connect.
   The plugin downloads a slim copy (current files only, not every old wallpaper version) and shows progress.
3. This time the repo is **not** empty. Click **Choose items** (or press `c`): a catalogue of every plugin, theme, AI skill/agent, changed shortcut, terminal, Hyprland file and application list in the repo, each with its state (New, Update, Same, Changed here, Both changed).
4. Tick what you want (or the tick-all icon on an open category), then **Apply** and confirm. Only the ticked items change. A timestamped backup is written under `~/.config/omarchy-backup.*` first, and **Undo last apply** on the Overview tab restores it.

**Receive from repo** updates, in one step, the items this machine already has (picked or applied before). Items new in the repo, and files this machine has its own never-synced version of, are listed in the report instead of taken; pick them in **Choose items**. On a machine that has never synced, Receive takes everything, and asks first with the item count, the size and how many of this machine's files it would replace.

After that, daily life is:

When the badge lights up, open the panel: **Receive from repo** brings the repo's updates here (it stops and asks when this machine changed too), **Send this machine** publishes this machine, and **Choose items** applies or sends only some items. Unticked items stay as they are on that machine.

All user themes under `~/.config/omarchy/themes/`, including wallpapers and videos, are included; each theme is its own item. The active theme is an item too; applying it runs `omarchy theme set` on the other machine. The README lists the AI folders (whole skill folders, Markdown elsewhere) and size limits.

Both machines should use the **same Sync Mesh version** (shown in the Overview tab). Update with `omarchy plugin update lfdm85.omarchy-sync-mesh --yes`, then restart the shell if prompted. Removing the plugin also forgets the linked repo, so a reinstall starts at Connect.

| You did this | Open the icon | Press |
| --- | --- | --- |
| Added a shortcut / plugin on this machine | Badge: local changes | **Send this machine** |
| Published from the other machine | Badge: incoming updates | **Receive from repo** |
| Want only one theme / plugin / skill | Choose items | Tick it, **Apply** |
| Both machines edited the same item | Choose → Both changed | Tick it and Apply (repo wins) or Send (this machine wins) |

---

## If something goes wrong

**“Git could not authenticate”**  
The bar will not ask for a password. Run `gh auth login` or fix SSH, then click refresh (right-click the icon, or `r` in the panel).

**The repo was created Public by accident**  
GitHub → the repo → Settings → Danger Zone → Change repository visibility → Private. Do this before the first Send if you can.

**Connect says it is not an Omarchy config repo**  
You pointed at the wrong git URL (this plugin repo, a random project, a non-empty unrelated tree). Create a **new empty private** repo and paste that URL instead.

**I already have `~/Github/omarchy-config`**  
Use **Use this machine’s clone** on the setup screen instead of creating a second GitHub repo. The folder must already be a git checkout of your config.

**Secrets**  
Do not put API tokens, `.env` files, or private keys in the synced tree. If a hook needs a secret, read it from a file that lives only on the machine, outside the repo.

---

**"... stopped: nothing arrived for 90 seconds"**
The network stalled. Partial downloads were cleaned up; press **Retry**.

**"... above the storage limit" / "per-operation size limit"**
Nothing was changed. Press **Raise limit** under the error, or pick fewer items at a time. Limits are listed on the Overview tab under Storage; `config_sync.py settings` shows and changes them.

**"Another Sync Mesh operation is still running"**
A big download or upload is still going (maybe started by the automatic refresh). Wait for it, then press **Retry**.

**Applied something by mistake**
Press **Undo last apply** on the Overview tab. Files you edited after the apply are kept and listed.

## Keyboard while you set up

| Key | Action |
| --- | --- |
| Enter in the URL field | Connect |
| `r` | Refresh |
| `c` | Choose items (catalogue) |
| `a` | Apply the ticked items |
| `p` | Send the ticked items |
| `Esc` | Close the panel |
