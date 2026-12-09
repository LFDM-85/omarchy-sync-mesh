.pragma library

function repoName(url) {
  var raw = String(url || "").replace(/\/+$/, "")
  if (!raw) return "Config repo"
  raw = raw.replace(/\.git$/, "")
  var slash = raw.lastIndexOf("/")
  if (slash !== -1) raw = raw.substring(slash + 1)
  var colon = raw.lastIndexOf(":")
  if (colon !== -1 && raw.indexOf("/") === -1) raw = raw.substring(colon + 1)
  return raw || "Config repo"
}

function stateTitle(state) {
  switch (String(state || "")) {
    case "in-sync": return "In sync"
    case "ready": return "Ready to apply"
    case "empty": return "Empty repo — seed from this machine"
    case "local-ahead": return "Local changes"
    case "remote-ahead": return "Incoming updates"
    case "diverged": return "Both sides changed"
    case "conflicts": return "Merge conflicts"
    case "invalid": return "Not an Omarchy config"
    case "not-configured": return "Not linked"
    default: return "Omarchy Sync Mesh"
  }
}

function stateHint(state, status) {
  var localN = status && status.local_changes ? Number(status.local_changes) : 0
  var repoN = status && status.repo_changes ? Number(status.repo_changes) : 0
  var bothN = status && status.both_changed ? Number(status.both_changed) : 0
  var differs = status && status.unknown_differs ? Number(status.unknown_differs) : 0
  switch (String(state || "")) {
    case "in-sync":
      return "This machine matches the linked config repo."
    case "empty":
      return "This GitHub repo is empty (or only has a README). The tabs show this machine. Press Send this machine to seed the private repo, then use Apply on your other machines."
    case "ready":
      return "The repo looks like Omarchy config. Review shortcuts, plugins, and files, then Apply to this machine — or Publish if this machine is the source of truth."
    case "local-ahead":
      return localN === 1
        ? "1 local change is not in the repo yet. Publish to share it with your other machines."
        : localN + " local changes are not in the repo yet. Publish to share them with your other machines."
    case "remote-ahead":
      return "The repo has config this machine has not applied. Review the incoming files, then Apply."
    case "diverged":
      return "This machine and the repo both moved. Review Changes to pick a side item by item, or Resync from repo to make this machine match git (usual on a second machine)."
    case "conflicts":
      return "Git could not merge automatically. Keep the local copy or take the incoming copy for each conflicted file."
    case "invalid":
      return "The linked git repo is missing Hyprland / Omarchy config files."
    default:
      return "Paste the git URL of your omarchy-config repo to get started."
  }
}

function fileStatusLabel(status, removal) {
  if (removal) {
    // The file is gone from one side. Syncing it deletes, it does not copy.
    switch (String(status || "")) {
      case "local":
      case "added-local": return "Removed here"
      case "repo":
      case "added-repo": return "Removed in repo"
    }
  }
  switch (String(status || "")) {
    case "local": return "Local only"
    case "added-local": return "New on this machine"
    case "repo": return "Incoming"
    case "added-repo": return "New in repo"
    case "both": return "Both changed"
    case "differs": return "Different"
    case "identical": return "In sync"
    case "machine": return "This machine"
    default: return String(status || "")
  }
}

// Join a row's status label to its summary without saying the same thing twice.
// A bundle's summary comes from the backend already opening with its own status
// ("Removed here · 11 files"), so prefixing the label again renders as
// "Removed here · Removed here · 11 files". A loose file's summary does not, and
// still wants the prefix.
function statusPrefix(statusLabel, summary) {
  var st = String(statusLabel || "")
  if (!st) return ""
  var sum = String(summary || "")
  // Nothing to separate the label from: return it bare rather than leaving a
  // dangling "Removed here · " on a row whose summary is empty.
  if (!sum) return st
  if (sum === st || sum.indexOf(st + " ") === 0) return ""
  return st + " · "
}

function filesByStatus(files, statuses) {
  var wanted = {}
  for (var i = 0; i < statuses.length; i++) wanted[statuses[i]] = true
  var out = []
  var list = files || []
  for (var j = 0; j < list.length; j++) {
    if (wanted[list[j].status]) out.push(list[j])
  }
  return out
}

function isBundledPath(path) {
  var p = String(path || "")
  return p.indexOf("plugins/") === 0
    || p.indexOf("omarchy/hooks/") === 0
    || p.indexOf("omarchy/agents/") === 0
    || p.indexOf("omarchy/branding/") === 0
    || p.indexOf("omarchy/extensions/") === 0
    || p.indexOf("bin/") === 0
}

function reviewItem(kind, id, label, summary, status, typeLabel, both, changedCount, hidden, changes) {
  return {
    kind: kind,
    itemId: String(id || ""),
    label: String(label || ""),
    summary: String(summary || ""),
    status: status,
    typeLabel: typeLabel || "",
    both: !!both || String(status) === "both",
    changed_count: changedCount || 0,
    hidden: !!hidden,
    removal: false,
    changes: changes || []
  }
}

function unbundledFiles(files) {
  var out = []
  var list = files || []
  for (var i = 0; i < list.length; i++) {
    if (!isBundledPath(list[i].path)) out.push(list[i])
  }
  return out
}

function itemsOfKind(items, kind) {
  var out = []
  var list = items || []
  for (var i = 0; i < list.length; i++) {
    if (list[i].kind === kind) out.push(list[i])
  }
  return out
}

function categorizePath(path) {
  var p = String(path || "")
  if (p === "hypr/bindings.lua") return "shortcuts"
  if (p === "hypr/monitors.lua") return "displays"
  if (p.indexOf("hypr/") === 0) return "hyprland"
  if (p === "omarchy/theme.name" || p.indexOf("omarchy/themes/") === 0) return "theme"
  if (p.indexOf("plugins/") === 0) return "plugins"
  if (p.indexOf("packages/") === 0) return "apps"
  if (p === "omarchy/shell.json") return "shell"
  if (p.indexOf("terminals/") === 0) return "terminals"
  if (p.indexOf("omarchy/hooks/") === 0) return "hooks"
  if (p.indexOf("bin/") === 0) return "scripts"
  return "other"
}

function itemCategory(item) {
  if (!item) return "other"
  if (item.kind === "s") return "shortcuts"
  if (item.kind === "t") return "theme"
  if (item.kind === "p") return "plugins"
  if (item.kind === "g") {
    var id = String(item.itemId || "")
    if (id.indexOf("plugin:") === 0) return "plugins"
    if (id.indexOf("hooks:") === 0) return "hooks"
    if (id === "bin") return "scripts"
    return "other"
  }
  return categorizePath(item.itemId || item.path)
}

function itemsForCategory(items, cat) {
  var out = []
  var list = items || []
  for (var i = 0; i < list.length; i++) {
    if (itemCategory(list[i]) === cat) out.push(list[i])
  }
  return out
}

function filesForCategory(files, cat) {
  var out = []
  var list = files || []
  for (var i = 0; i < list.length; i++) {
    if (categorizePath(list[i].path) === cat) out.push(list[i])
  }
  return out
}

function pickedInItems(items, picks) {
  var n = 0
  var list = items || []
  var map = picks || {}
  for (var i = 0; i < list.length; i++) {
    if (map[list[i].kind + ":" + list[i].itemId]) n++
  }
  return n
}

function isItemHidden(kind, id, hiddenMap, item) {
  if (item && item.hidden) return true
  if (!hiddenMap) return false
  var key = kind + ":" + id
  if (hiddenMap[key] || hiddenMap[id]) return true
  if (kind === "f") {
    var p = String(id || "")
    if (p.indexOf("plugins/") === 0) {
      var pid = p.split("/")[1] || ""
      if (pid && (hiddenMap["g:plugin:" + pid] || hiddenMap["p:" + pid] || hiddenMap["plugin:" + pid])) return true
    }
    if (p.indexOf("omarchy/hooks/") === 0) {
      var parts = p.split("/")
      if (parts.length >= 3) {
        var ev = parts[2].replace(".d", "")
        if (hiddenMap["g:hooks:" + ev] || hiddenMap["hooks:" + ev]) return true
      }
    }
    if (p.indexOf("omarchy/agents/") === 0 && (hiddenMap["g:agents"] || hiddenMap["agents"])) return true
    if (p.indexOf("omarchy/branding/") === 0 && (hiddenMap["g:branding"] || hiddenMap["branding"])) return true
    if (p.indexOf("omarchy/extensions/") === 0 && (hiddenMap["g:extensions"] || hiddenMap["extensions"])) return true
    if (p.indexOf("bin/") === 0 && (hiddenMap["g:bin"] || hiddenMap["bin"])) return true
    if ((p === "omarchy/theme.name" || p.indexOf("omarchy/themes/") === 0) && (hiddenMap["t:selected"] || hiddenMap["t:theme"] || hiddenMap["theme"])) return true
  } else if (kind === "g") {
    var raw = String(id || "")
    if (raw.indexOf("plugin:") === 0) {
      var gpid = raw.substring(7)
      if (hiddenMap["p:" + gpid] || hiddenMap[gpid]) return true
    }
  } else if (kind === "p") {
    if (hiddenMap["g:plugin:" + id] || hiddenMap["plugin:" + id]) return true
  }
  return false
}

function hasVisibleShortcutDiffs(shortcuts, hiddenMap) {
  var list = shortcuts || []
  for (var i = 0; i < list.length; i++) {
    if (isItemHidden("s", list[i].keys, hiddenMap, list[i])) continue
    return true
  }
  return false
}

function appendThemes(out, list, hiddenMap) {
  var rows = list || []
  for (var i = 0; i < rows.length; i++) {
    var t = rows[i]
    var id = t.id || "selected"
    if (isItemHidden("t", id, hiddenMap, t)) continue
    out.push(reviewItem("t", id, t.display || t.slug, t.slug, t.status, "Theme", t.status === "both", 0, false))
  }
}

function appendShortcuts(out, list, summaryField, both, hiddenMap) {
  var rows = list || []
  for (var i = 0; i < rows.length; i++) {
    var s = rows[i]
    if (isItemHidden("s", s.keys, hiddenMap, s)) continue
    var sum = summaryField === "detail" ? (s.detail || s.label || "") : (s.label || "")
    out.push(reviewItem("s", s.keys, s.keys, sum, s.status, "Shortcut", both || s.status === "both", 0, false))
  }
}

function appendBundles(out, list, both, hiddenMap) {
  var rows = list || []
  for (var i = 0; i < rows.length; i++) {
    var b = rows[i]
    if (isItemHidden("g", b.id, hiddenMap, b)) continue
    var typeLabel = b.kind === "plugin" ? "Plugin" : "Folder"
    var n = Number(b.changed_count || (b.files ? b.files.length : 0) || 0)
    var sum = b.summary || (n + (n === 1 ? " file" : " files"))
    var bundleRow = reviewItem("g", b.id, b.name || b.plugin_id || b.id, sum, b.status, typeLabel, both || b.status === "both", n, false)
    bundleRow.removal = !!b.removal
    out.push(bundleRow)
  }
}

function appendLooseFiles(out, files, both, hiddenMap) {
  var rows = files || []
  for (var i = 0; i < rows.length; i++) {
    var f = rows[i]
    var p = String(f.path || "")
    if (!p || isBundledPath(p) || p.indexOf("plugins/lfdm85.omarchy-sync-mesh") === 0) continue
    if (isItemHidden("f", p, hiddenMap, f)) continue
    var sum = f.semantic_summary || f.summary || ""
    var fileRow = reviewItem("f", p, p, sum, f.status, "File", both || f.status === "both", 0, false, f.changes || [])
    fileRow.removal = !!f.removal
    out.push(fileRow)
  }
}

function buildIncomingItems(theme, addedShortcuts, changedShortcuts, bundles, files, allFiles, hiddenMap) {
  var out = []
  appendThemes(out, theme, hiddenMap)
  appendShortcuts(out, addedShortcuts, "label", false, hiddenMap)
  appendShortcuts(out, changedShortcuts, "detail", false, hiddenMap)
  appendBundles(out, bundles, false, hiddenMap)
  appendLooseFiles(out, files, false, hiddenMap)
  return out
}

function buildOutgoingItems(theme, addedShortcuts, changedShortcuts, bundles, files, allFiles, hiddenMap) {
  var out = []
  appendThemes(out, theme, hiddenMap)
  appendShortcuts(out, addedShortcuts, "label", false, hiddenMap)
  appendShortcuts(out, changedShortcuts, "detail", false, hiddenMap)
  appendBundles(out, bundles, false, hiddenMap)
  appendLooseFiles(out, files, false, hiddenMap)
  return out
}

function buildBothItems(theme, shortcuts, bundles, files, allFiles, hiddenMap) {
  var out = []
  appendThemes(out, theme, hiddenMap)
  appendShortcuts(out, shortcuts, "label", true, hiddenMap)
  appendBundles(out, bundles, true, hiddenMap)
  appendLooseFiles(out, files, true, hiddenMap)
  return out
}

function buildHiddenItems(theme, shortcuts, bundles, files, allFiles, hiddenMap) {
  var out = []
  var seen = {}
  function addHidden(kind, id, label, summary, status, typeLabel, both, count, removal) {
    var key = kind + ":" + id
    if (seen[key]) return
    seen[key] = true
    var row = reviewItem(kind, id, label, summary, status, typeLabel, both, count, true)
    row.removal = !!removal
    out.push(row)
  }

  var tList = theme || []
  for (var ti = 0; ti < tList.length; ti++) {
    var t = tList[ti]
    var tid = t.id || "selected"
    if (isItemHidden("t", tid, hiddenMap, t)) {
      addHidden("t", tid, t.display || t.slug, t.slug, t.status, "Theme", t.status === "both", 0)
    }
  }

  var sList = shortcuts || []
  for (var si = 0; si < sList.length; si++) {
    var s = sList[si]
    if (isItemHidden("s", s.keys, hiddenMap, s)) {
      addHidden("s", s.keys, s.keys, s.label || s.detail || "", s.status, "Shortcut", s.status === "both", 0)
    }
  }

  var bList = bundles || []
  for (var bi = 0; bi < bList.length; bi++) {
    var b = bList[bi]
    if (isItemHidden("g", b.id, hiddenMap, b)) {
      var typeLabel = b.kind === "plugin" ? "Plugin" : "Folder"
      var n = Number(b.changed_count || (b.files ? b.files.length : 0) || 0)
      var sum = b.summary || (n + (n === 1 ? " file" : " files"))
      addHidden("g", b.id, b.name || b.plugin_id || b.id, sum, b.status, typeLabel, b.status === "both", n, b.removal)
    }
  }

  var fList = files || []
  for (var fi = 0; fi < fList.length; fi++) {
    var f = fList[fi]
    var p = String(f.path || "")
    if (!p || f.status === "identical" || f.status === "machine") continue
    if (p.indexOf("plugins/lfdm85.omarchy-sync-mesh") === 0) continue
    if (isItemHidden("f", p, hiddenMap, f)) {
      var parentHidden = false
      if (p.indexOf("plugins/") === 0) {
        var pid = p.split("/")[1] || ""
        if (pid && (isItemHidden("g", "plugin:" + pid, hiddenMap, null) || isItemHidden("p", pid, hiddenMap, null)))
          parentHidden = true
      }
      if (!parentHidden) {
        addHidden("f", p, p, f.summary || "", f.status, "File", f.status === "both", 0, f.removal)
      }
    }
  }

  return out
}

function countBy(files, statuses) {
  return filesByStatus(files, statuses).length
}

// Text helpers take an optional translator `tr` ({ t(key) } from the panel's
// catalog). Without one, or for a key the catalog lacks, they return English.
function tx(tr, key, english) {
  if (tr && tr.t) {
    var s = tr.t(key)
    if (s && s !== key) return s
  }
  return english
}

// A counted label: the translator's plural form for n, or the English one.
function txn(tr, key, n, englishOne, englishOther) {
  var count = Number(n)
  if (tr && tr.n) {
    var s = tr.n(key, count)
    if (s && s !== key) return s.replace("%1", count)
  }
  return (count === 1 ? englishOne : englishOther).replace("%1", count)
}

function relativeAgo(iso, tr) {
  if (!iso) return tx(tr, "time.never", "never")
  var then = Date.parse(iso)
  if (!isFinite(then)) return iso
  var seconds = Math.max(0, Math.floor((Date.now() - then) / 1000))
  if (seconds < 60) return tx(tr, "time.justNow", "just now")
  if (seconds < 3600) return tx(tr, "time.minutes", "%1m ago").replace("%1", Math.floor(seconds / 60))
  if (seconds < 86400) return tx(tr, "time.hours", "%1h ago").replace("%1", Math.floor(seconds / 3600))
  return tx(tr, "time.days", "%1d ago").replace("%1", Math.floor(seconds / 86400))
}

// ---------------------------------------------------------------- catalogue
// The catalogue (diff.catalogue from the backend) lists every plugin, theme,
// AI skill, shortcut and config file as one pickable entry. Picks are a map
// of entry id -> true. Only picked entries are ever sent to the backend.

function formatBytes(n) {
  var v = Number(n || 0)
  var units = ["B", "KB", "MB", "GB"]
  var i = 0
  while (v >= 1024 && i < units.length - 1) { v = v / 1024; i++ }
  if (i === 0) return Math.round(v) + " B"
  return (v < 10 ? v.toFixed(1) : String(Math.round(v))) + " " + units[i]
}

function entriesForCategory(entries, cat, showSame) {
  var out = []
  var list = entries || []
  for (var i = 0; i < list.length; i++) {
    var e = list[i]
    if (e.category !== cat) continue
    if (!showSame && e.state === "same") continue
    out.push(e)
  }
  return out
}

function canDo(entry, direction) {
  if (!entry) return false
  return direction === "apply" ? !!entry.can_apply : !!entry.can_publish
}

// Backend arguments for the picked entries in one direction, plus what the
// confirm step needs to say: the names that will change, those that run code,
// and picked entries that have nothing to do in this direction.
function catalogueSelection(entries, picks, direction) {
  var list = entries || []
  var map = picks || {}
  var args = []
  var names = []
  var codeNames = []
  var nothing = []
  var bytes = 0
  for (var i = 0; i < list.length; i++) {
    var e = list[i]
    if (!map[e.id]) continue
    if (!canDo(e, direction)) { nothing.push(e.name); continue }
    args.push("--item", e.id)
    names.push(e.name)
    if (e.runs_code) codeNames.push(e.name)
    bytes += Number(direction === "apply" ? e.repo_bytes : e.local_bytes) || 0
  }
  return { args: args, names: names, codeNames: codeNames, nothing: nothing, count: names.length, bytes: bytes }
}

function pickedCount(entries, picks) {
  var n = 0
  var list = entries || []
  var map = picks || {}
  for (var i = 0; i < list.length; i++) if (map[list[i].id]) n++
  return n
}

// Tick every entry of a category that has something to do in `direction`.
function pickCategory(entries, picks, cat, direction, on) {
  var next = {}
  var keys = Object.keys(picks || {})
  for (var k = 0; k < keys.length; k++) next[keys[k]] = picks[keys[k]]
  var list = entries || []
  for (var i = 0; i < list.length; i++) {
    var e = list[i]
    if (e.category !== cat) continue
    if (on && !canDo(e, direction)) continue
    next[e.id] = !!on
  }
  return next
}

// Lines for the result card after Send / Apply.
function reportLines(report) {
  if (!report) return []
  var out = []
  var moved = report.moved || []
  for (var i = 0; i < moved.length; i++) {
    var g = moved[i]
    var items = (g.items || []).slice(0, 4).join(", ")
    var more = (g.items || []).length > 4 ? " +" + ((g.items || []).length - 4) + " more" : ""
    var size = Number(g.bytes || 0) > 0 ? " · " + formatBytes(g.bytes) : ""
    out.push(g.title + ": " + items + more + size)
  }
  return out
}

function leftOutLines(report, limit) {
  if (!report) return []
  var list = report.left_out || []
  var n = limit || 6
  var out = []
  for (var i = 0; i < list.length && i < n; i++) out.push(list[i].path + " — " + list[i].reason)
  var total = Number(report.left_out_count || list.length)
  if (total > n) out.push("… and " + (total - n) + " more")
  return out
}

function catalogueStateShort(state, tr) {
  var key = String(state || "")
  if (tr && key) {
    var translated = tx(tr, "state." + key, "")
    if (translated) return translated
  }
  switch (key) {
    case "same": return "Same"
    case "new": return "New"
    case "update": return "Update"
    case "changed-here": return "Changed here"
    case "only-here": return "Only here"
    case "conflict": return "Both changed"
    case "removed-in-repo": return "Deleted in repo"
    case "removed-here": return "Deleted here"
    case "not-picked": return "Not picked"
    default: return String(state || "")
  }
}

// Counts for the Sync tab: items the repo could bring here, items this
// machine could send.
function catalogueCounts(entries) {
  var toReceive = 0
  var toSend = 0
  var list = entries || []
  for (var i = 0; i < list.length; i++) {
    var st = list[i].state
    if (list[i].can_apply && (st === "new" || st === "update" || st === "conflict" || st === "removed-in-repo")) toReceive++
    if (list[i].can_publish && (st === "only-here" || st === "changed-here" || st === "conflict" || st === "removed-here")) toSend++
  }
  return { receive: toReceive, send: toSend }
}

// Nerd Font glyph for each catalogue category (the md- set the bar uses).
function categoryIcon(category) {
  switch (String(category || "")) {
    case "plugins": return "󰐱"
    case "themes": return "󰏘"
    case "ai": return "󰚩"
    case "shortcuts": return "󰌌"
    case "hyprland": return "󰖯"
    case "shell": return "󰍜"
    case "terminals": return "󰆍"
    case "packages": return "󰏖"
    case "machine": return "󰍹"
    default: return "󰈔"
  }
}

// "a, b, c +2 more"
function itemsLine(items, limit, tr) {
  var list = items || []
  var n = limit || 4
  var head = list.slice(0, n).join(", ")
  return list.length > n ? tx(tr, "list.more", "%1 +%2 more").replace("%1", head).replace("%2", list.length - n) : head
}

// One caption under a category title: only the counts that matter.
function categorySummary(cat, picked, tr) {
  // Short meta: what the repo brings, what this machine could send, what is
  // ticked. Items left out on purpose earlier are not news, so they only
  // show when nothing else does.
  var parts = []
  var notPicked = Number(cat.not_picked || 0)
  var toApply = Number(cat.to_apply || 0) - notPicked
  if (toApply > 0) parts.push(txn(tr, "category.toApply", toApply, "%1 to apply", "%1 to apply"))
  if (Number(cat.to_publish || 0) > 0) parts.push(txn(tr, "category.toSend", cat.to_publish, "%1 to send", "%1 to send"))
  if (Number(picked || 0) > 0) parts.push(txn(tr, "category.ticked", picked, "%1 ticked", "%1 ticked"))
  if (parts.length === 0) parts.push(notPicked > 0
    ? txn(tr, "category.notPicked", notPicked, "%1 not picked", "%1 not picked")
    : txn(tr, "category.allSame", cat.in_repo, "%1 in repo · all the same", "%1 in repo · all the same"))
  return parts.join(" · ")
}

// Colour role of a catalogue state: accent for what the repo brings,
// foreground for what is only here, urgent for both sides, dim for the rest.
function stateTone(state) {
  switch (String(state || "")) {
    case "new":
    case "update": return "accent"
    case "changed-here":
    case "only-here": return "foreground"
    case "conflict": return "urgent"
    default: return "dim"
  }
}
