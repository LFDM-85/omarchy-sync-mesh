import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "lfdm85.omarchy-sync-mesh"
  ipcTarget: "lfdm85.omarchy-sync-mesh"
  manageIpc: false

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: Commons.Color.urgent
  readonly property color muted: Commons.Color.muted
  // Secondary text the way the built-in panels tint it.
  readonly property color dim: Qt.darker(foreground, 1.4)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property string scriptPath: String(Qt.resolvedUrl("scripts/config_sync.py")).replace(/^file:\/\//, "")

  property bool busy: false
  property string lastError: ""
  property string lastMessage: ""
  property string pendingAction: ""
  property var pendingArgs: []
  property string pendingStdin: ""
  property string repoUrlInput: ""
  property int activeTab: 0
  property bool includeMachine: false
  property bool editingRepo: false
  property string confirmKind: ""
  property var bothPicks: ({})
  property var picks: ({})
  property var status: ({})
  property var inspect: null
  property var diffFiles: []
  property var shortcutDiffs: []
  property var pluginDiffs: []
  property var bundleDiffs: []
  property var themeDiff: null
  property bool openOnChanges: false
  property bool showingHidden: false
  // Catalogue: every plugin / theme / skill / shortcut / file as one entry.
  property var catalogue: ({ entries: [], categories: [] })
  property var catPicks: ({})
  property var openCats: ({})
  property bool showSame: false
  // Long operations: progress lines streamed on stderr, elapsed time, retry.
  property string progressText: ""
  property double busySince: 0
  property int busySeconds: 0
  property var lastArgs: []
  property string lastStdinData: ""
  property var lastFailure: null
  property var lastReport: null
  readonly property var catalogueEntries: (catalogue && catalogue.entries) ? catalogue.entries : []
  readonly property var catalogueCategories: (catalogue && catalogue.categories) ? catalogue.categories : []
  readonly property var applySelection: Model.catalogueSelection(catalogueEntries, catPicks, "apply")
  readonly property var publishSelection: Model.catalogueSelection(catalogueEntries, catPicks, "publish")
  readonly property var catCounts: Model.catalogueCounts(catalogueEntries)
  readonly property bool firstSync: configured && !(status && status.has_baseline)
  readonly property string heroIconText: busy ? "󰑓" : ((alarming || syncState === "error") ? "󱋖" : (configured ? "󰓦" : "󰓨"))
  readonly property string heroStatus: {
    if (!configured) return busy ? "Connecting…" : "Not linked"
    if (busy) {
      var what = progressText || (pendingAction === "connect" ? "Downloading the config repo…" : "Working…")
      return what + (busySeconds >= 3 ? " · " + busySeconds + " s" : "")
    }
    var repo = Model.repoName(status.repo_url)
    if (syncState === "error") return "Could not read " + repo
    if (syncState === "invalid") return "Not an Omarchy config repo"
    if (syncState === "conflicts") return "Merge conflicts · " + repo
    if (syncState === "empty") return "Empty repo · " + repo
    if (alarming) return "Changed on both sides · " + repo
    if (syncState === "in-sync") return "In sync · " + repo
    var parts = []
    if (catCounts.receive > 0) parts.push(catCounts.receive + " to receive")
    if (catCounts.send > 0) parts.push(catCounts.send + " to send")
    return (parts.length ? parts.join(" · ") : "In sync") + " · " + repo
  }
  // The panel offers Raise limit as a button, so the terminal hint that the
  // same message carries for CLI users is left out here.
  readonly property string errorShown: {
    var e = String(lastError || "")
    var cut = e.indexOf(" Press Raise limit")
    return (cut > 0 && lastFailure && lastFailure.suggested_mib) ? e.substring(0, cut) : e
  }
  readonly property string summaryText: {
    if (busy) return "Working. You can close the panel; the result shows here."
    if (syncState === "error") return "Nothing on this machine was changed."
    if (syncState === "invalid") return "This repo holds no Omarchy config. Check the remote under Repo."
    if (syncState === "conflicts") return "Git could not merge. Pick a side for each file in Choose."
    if (syncState === "empty") return "The repo is empty. Send this machine to seed it."
    if (firstSync) return "New machine: choose what to apply. Nothing changes until you confirm."
    // The backend says in one sentence why the state is what it is (for
    // example items left out on purpose, or files newer in the repo while
    // the commits match), so the label never contradicts ahead/behind.
    var why = String((status && status.sync_reason) || "")
    if (why && syncState === reportedSyncState) return why
    if (alarming) return "This machine and the repo both changed. Decide item by item in Choose."
    if (catCounts.receive + catCounts.send > 0) return "Choose items to pick, or take or send everything at once."
    return "This machine matches the repo."
  }

  readonly property bool configured: !!(status && status.configured)
  // A profile published here but never applied from another machine is treated
  // as the source profile. It can be inspected, not applied onto itself.
  readonly property bool sourceMachine: configured && !!(status && status.last_publish_at) && !(status && status.last_apply_at)
  readonly property string reportedSyncState: String((status && status.sync_state) || (configured ? "in-sync" : "not-configured"))
  readonly property string syncState: {
    var raw = reportedSyncState
    // File-level "incoming" with nothing to review (comment-only bindings.lua,
    // hidden rows) must not keep the header on Incoming updates.
    if ((raw === "remote-ahead" || raw === "local-ahead") && !hasReviewable) {
      var ahead = Number((status && status.ahead) || 0)
      var behind = Number((status && status.behind) || 0)
      if (ahead === 0 && behind === 0)
        return "in-sync"
    }
    return raw
  }
  readonly property bool alarming: syncState === "conflicts" || syncState === "diverged" || syncState === "invalid"
  readonly property bool pending: syncState === "ready" || syncState === "empty" || syncState === "remote-ahead" || syncState === "local-ahead" || alarming
  readonly property color stateColor: alarming ? urgent : (pending ? accent : foreground)
  readonly property var tabs: [
    { name: "Sync", icon: "󰑐" },
    { name: "Choose", icon: "󰦓" }
  ]
  readonly property var allReviewItems: incomingItems.concat(outgoingItems).concat(bothItems)
  // Deletions are opt-in, so they are only ever a surprise if the confirm step stays silent.
  function selectedRemovals(direction) {
    var _ = root.picks
    var items = direction === "apply" ? incomingItems : outgoingItems
    var out = []
    for (var i = 0; i < items.length; i++) {
      var it = items[i]
      if (it.removal && root.isPicked(it.kind, it.itemId)) out.push(it.label)
    }
    return out
  }

  readonly property var hiddenMap: {
    var map = {}
    var list = (status && status.hidden) ? status.hidden : []
    for (var i = 0; i < list.length; i++) {
      map[list[i]] = true
    }
    return map
  }

  readonly property var incomingFiles: Model.filesByStatus(otherFiles, ["repo", "added-repo"])
  readonly property var localFiles: Model.filesByStatus(otherFiles, ["local", "added-local"])
  readonly property var bothFiles: Model.filesByStatus(otherFiles, ["both"])
  readonly property var differsFiles: Model.filesByStatus(otherFiles, ["differs"])
  readonly property var conflictFiles: (status && status.conflicts) ? status.conflicts : []
  readonly property var otherFiles: {
    var out = []
    for (var i = 0; i < diffFiles.length; i++) {
      var f = diffFiles[i]
      if (f.status === "identical" || f.status === "machine") continue
      if (!includeMachine && !f.portable) continue
      if (Model.isBundledPath(f.path)) continue
      if (f.group === "theme" && f.path !== "omarchy/theme.name") continue
      // Per-shortcut rows replace the whole bindings.lua file. If the parser
      // found no bind-level drift (comments, or unbind-then-bind that used to
      // collapse), keep the file so Incoming/Outgoing is not an empty header.
      if (f.path === "hypr/bindings.lua" && Model.hasVisibleShortcutDiffs(shortcutDiffs, hiddenMap)) continue
      out.push(f)
    }
    return out
  }
  readonly property var incomingShortcuts: Model.filesByStatus(shortcutDiffs, ["repo", "added-repo"])
  readonly property var incomingAddedShortcuts: Model.filesByStatus(shortcutDiffs, ["added-repo"])
  readonly property var incomingChangedShortcuts: Model.filesByStatus(shortcutDiffs, ["repo"])
  readonly property var localShortcuts: Model.filesByStatus(shortcutDiffs, ["local", "added-local"])
  readonly property var localAddedShortcuts: Model.filesByStatus(shortcutDiffs, ["added-local"])
  readonly property var localChangedShortcuts: Model.filesByStatus(shortcutDiffs, ["local"])
  readonly property var bothShortcuts: Model.filesByStatus(shortcutDiffs, ["both"])
  readonly property var incomingPlugins: Model.filesByStatus(pluginDiffs, ["repo", "added-repo"])
  readonly property var localPlugins: Model.filesByStatus(pluginDiffs, ["local", "added-local"])
  readonly property var bothPlugins: Model.filesByStatus(pluginDiffs, ["both"])
  readonly property var differsPlugins: Model.filesByStatus(pluginDiffs, ["differs"])
  readonly property var incomingBundles: Model.filesByStatus(bundleDiffs, ["repo", "added-repo", "differs"])
  readonly property var localBundles: Model.filesByStatus(bundleDiffs, ["local", "added-local"])
  readonly property var bothBundles: Model.filesByStatus(bundleDiffs, ["both"])
  readonly property var incomingTheme: {
    if (!themeDiff) return []
    var st = String(themeDiff.status)
    if (st === "repo" || st === "added-repo" || st === "differs") return [themeDiff]
    return []
  }
  readonly property var outgoingTheme: {
    if (!themeDiff) return []
    var st = String(themeDiff.status)
    if (st === "local" || st === "added-local") return [themeDiff]
    return []
  }
  readonly property var bothTheme: {
    if (!themeDiff) return []
    if (String(themeDiff.status) === "both") return [themeDiff]
    return []
  }
  readonly property var incomingItems: Model.buildIncomingItems(incomingTheme, incomingAddedShortcuts, incomingChangedShortcuts, incomingBundles, incomingFiles.concat(differsFiles), diffFiles, hiddenMap)
  readonly property var outgoingItems: Model.buildOutgoingItems(outgoingTheme, localAddedShortcuts, localChangedShortcuts, localBundles, localFiles, diffFiles, hiddenMap)
  readonly property var bothItems: Model.buildBothItems(bothTheme, bothShortcuts, bothBundles, bothFiles, diffFiles, hiddenMap)
  readonly property var hiddenItems: Model.buildHiddenItems((themeDiff ? [themeDiff] : []), shortcutDiffs, bundleDiffs, diffFiles, diffFiles, hiddenMap)
  readonly property int incomingCount: incomingItems.length
  readonly property int outgoingCount: outgoingItems.length
  readonly property int bothCount: bothItems.length
  readonly property int hiddenCount: hiddenItems.length
  readonly property int incomingPicked: {
    var _ = picks
    return Model.pickedInItems(incomingItems, picks)
  }
  readonly property int outgoingPicked: {
    var _ = picks
    return Model.pickedInItems(outgoingItems, picks)
  }
  readonly property int bothPicked: {
    var _ = picks
    return Model.pickedInItems(bothItems, picks)
  }
  readonly property bool hasReviewable: incomingCount + outgoingCount + bothCount + conflictFiles.length > 0
  readonly property int unresolvedBoth: {
    var n = 0
    var i
    for (i = 0; i < bothFiles.length; i++) {
      if (isPicked("f", bothFiles[i].path) && !bothPicks[bothFiles[i].path]) n++
    }
    for (i = 0; i < bothShortcuts.length; i++) {
      if (isPicked("s", bothShortcuts[i].keys) && !bothPicks["s:" + bothShortcuts[i].keys]) n++
    }
    for (i = 0; i < bothPlugins.length; i++) {
      if (isPicked("p", bothPlugins[i].id) && !bothPicks["p:" + bothPlugins[i].id]) n++
    }
    for (i = 0; i < bothBundles.length; i++) {
      if (isPicked("g", bothBundles[i].id) && !bothPicks["g:" + bothBundles[i].id]) n++
    }
    if (themeDiff && themeDiff.status === "both" && isPicked("t", "selected") && !bothPicks["t:selected"]) n++
    return n
  }

  function hideItem(kind, id) {
    var key = pickId(kind, id)
    run(["hide", key])
  }

  function unhideItem(kind, id) {
    var key = pickId(kind, id)
    run(["unhide", key])
  }

  function unhideAll() {
    run(["unhide", "--all"])
  }

  function refresh(fetch) {
    run(["snapshot"].concat(fetch ? ["--fetch"] : []))
  }

  // One-click receiver flow: fetch the repo and install everything portable.
  // The helper deliberately stops for local edits or conflicts instead of
  // overwriting them, then this panel opens the review workspace.
  function refreshAndApply() {
    if (!configured) {
      lastError = "Connect the source repository first."
      return
    }
    openOnChanges = false
    run(["sync"])
  }

  function connectRepo() {
    var url = String(repoUrlInput || "").trim()
    if (!url) {
      lastError = "Paste a git URL or a local path to your omarchy-config repo."
      return
    }
    lastError = ""
    run(["connect", "--stdin"], url)
  }

  function cloneMap(obj) {
    var next = {}
    var keys = Object.keys(obj || {})
    for (var i = 0; i < keys.length; i++) next[keys[i]] = obj[keys[i]]
    return next
  }

  function pickId(kind, id) { return kind + ":" + id }

  function isPicked(kind, id) { return !!picks[pickId(kind, id)] }

  function togglePick(kind, id) {
    var key = pickId(kind, id)
    var next = cloneMap(picks)
    next[key] = !next[key]
    picks = next
  }

  function setPicked(kind, id, on) {
    var next = cloneMap(picks)
    next[pickId(kind, id)] = on
    picks = next
  }

  function seedPicks() {
    var next = {}
    var i, key, item
    for (i = 0; i < otherFiles.length; i++) {
      item = otherFiles[i]
      key = pickId("f", item.path)
      next[key] = (key in picks) ? picks[key] : !!(item.default_apply || item.default_publish || item.status === "differs")
    }
    for (i = 0; i < shortcutDiffs.length; i++) {
      item = shortcutDiffs[i]
      key = pickId("s", item.keys)
      next[key] = (key in picks) ? picks[key] : !!(item.default_apply || item.default_publish)
    }
    for (i = 0; i < pluginDiffs.length; i++) {
      item = pluginDiffs[i]
      key = pickId("p", item.id)
      // Plugins run code: never default-check an incoming one, only ever an outgoing publish.
      next[key] = (key in picks) ? picks[key] : !!item.default_publish
    }
    for (i = 0; i < bundleDiffs.length; i++) {
      item = bundleDiffs[i]
      key = pickId("g", item.id)
      // Hooks/agents/branding/extensions/bin run code or steer an agent: same rule as plugins.
      next[key] = (key in picks) ? picks[key] : !!item.default_publish
    }
    if (themeDiff) {
      key = pickId("t", "selected")
      next[key] = (key in picks) ? picks[key] : !!(themeDiff.default_apply || themeDiff.default_publish || themeDiff.status === "differs")
    }
    function seedReview(list) {
      var rows = list || []
      var ri, row, rkey, st
      for (ri = 0; ri < rows.length; ri++) {
        row = rows[ri]
        rkey = pickId(row.kind, row.itemId)
        if (rkey in next) continue
        st = String(row.status || "")
        next[rkey] = st === "repo" || st === "added-repo" || st === "differs" || st === "local" || st === "added-local" || st === "both"
      }
    }
    seedReview(incomingItems)
    seedReview(outgoingItems)
    seedReview(bothItems)
    picks = next
  }

  function reviewChanges() { activeTab = 1 }

  function shortcutDiffFor(keys) {
    var k = String(keys || "")
    for (var i = 0; i < shortcutDiffs.length; i++)
      if (String(shortcutDiffs[i].keys) === k) return shortcutDiffs[i]
    return null
  }

  function pluginDiffFor(id) {
    var k = String(id || "")
    for (var i = 0; i < pluginDiffs.length; i++)
      if (String(pluginDiffs[i].id) === k) return pluginDiffs[i]
    return null
  }

  function fileDiffFor(path) {
    var k = String(path || "")
    for (var i = 0; i < otherFiles.length; i++)
      if (String(otherFiles[i].path) === k) return otherFiles[i]
    return null
  }

  function bulkPick(mode) {
    var next = cloneMap(picks)
    var keys = Object.keys(next)
    var i, k, on
    function sideOf(key) {
      if (key.indexOf("s:") === 0) {
        for (i = 0; i < shortcutDiffs.length; i++)
          if (pickId("s", shortcutDiffs[i].keys) === key)
            return shortcutDiffs[i].status
      } else if (key.indexOf("p:") === 0) {
        for (i = 0; i < pluginDiffs.length; i++)
          if (pickId("p", pluginDiffs[i].id) === key)
            return pluginDiffs[i].status
      } else if (key.indexOf("f:") === 0) {
        for (i = 0; i < otherFiles.length; i++)
          if (pickId("f", otherFiles[i].path) === key)
            return otherFiles[i].status
      } else if (key.indexOf("g:") === 0) {
        for (i = 0; i < bundleDiffs.length; i++)
          if (pickId("g", bundleDiffs[i].id) === key)
            return bundleDiffs[i].status
      } else if (key === pickId("t", "selected") && themeDiff) {
        return themeDiff.status
      }
      return ""
    }
    for (var ki = 0; ki < keys.length; ki++) {
      k = keys[ki]
      var st = sideOf(k)
      if (mode === "all") on = true
      else if (mode === "none") on = false
      else if (mode === "in") on = st === "repo" || st === "added-repo" || st === "differs" || st === "both"
      else on = st === "local" || st === "added-local" || st === "differs" || st === "both"
      next[k] = on
    }
    picks = next
  }

  function selectedApplyFiles() {
    var out = []
    var i, f
    for (i = 0; i < otherFiles.length; i++) {
      f = otherFiles[i]
      if (!isPicked("f", f.path)) continue
      if (f.status === "both") {
        if (bothPicks[f.path] === "repo") out.push(f.path)
        continue
      }
      if (f.status === "repo" || f.status === "added-repo" || f.status === "differs") out.push(f.path)
    }
    return out
  }

  function selectedPublishFiles() {
    var out = []
    var i, f
    for (i = 0; i < otherFiles.length; i++) {
      f = otherFiles[i]
      if (!isPicked("f", f.path)) continue
      if (f.status === "both") {
        if (bothPicks[f.path] === "local") out.push(f.path)
        continue
      }
      if (f.status === "local" || f.status === "added-local" || f.status === "differs") out.push(f.path)
    }
    return out
  }

  function selectedApplyShortcuts() {
    var out = []
    var i, s
    for (i = 0; i < shortcutDiffs.length; i++) {
      s = shortcutDiffs[i]
      if (!isPicked("s", s.keys)) continue
      if (s.status === "both") {
        if (bothPicks["s:" + s.keys] === "repo") out.push(s.keys)
        continue
      }
      if (s.status === "added-repo" || s.status === "repo" || s.status === "differs") out.push(s.keys)
    }
    return out
  }

  function selectedPublishShortcuts() {
    var out = []
    var i, s
    for (i = 0; i < shortcutDiffs.length; i++) {
      s = shortcutDiffs[i]
      if (!isPicked("s", s.keys)) continue
      if (s.status === "both") {
        if (bothPicks["s:" + s.keys] === "local") out.push(s.keys)
        continue
      }
      if (s.status === "added-local" || s.status === "local") out.push(s.keys)
    }
    return out
  }

  function pluginIdFromBundle(id) {
    var raw = String(id || "")
    if (raw.indexOf("plugin:") === 0) return raw.substring(7)
    return raw
  }

  function selectedApplyPlugins() {
    var out = []
    var seen = {}
    var i, b, pid
    for (i = 0; i < bundleDiffs.length; i++) {
      b = bundleDiffs[i]
      if (b.kind !== "plugin" || !isPicked("g", b.id)) continue
      if (b.status === "both") {
        if (bothPicks["g:" + b.id] !== "repo") continue
      } else if (!(b.status === "added-repo" || b.status === "repo" || b.status === "differs")) {
        continue
      }
      pid = b.plugin_id || pluginIdFromBundle(b.id)
      if (pid && !seen[pid]) { seen[pid] = true; out.push(pid) }
    }
    for (i = 0; i < incomingItems.length; i++) {
      b = incomingItems[i]
      if (b.kind !== "g" || b.typeLabel !== "Plugin" || !isPicked("g", b.itemId)) continue
      pid = pluginIdFromBundle(b.itemId)
      if (pid && !seen[pid]) { seen[pid] = true; out.push(pid) }
    }
    return out
  }

  function selectedBundleFiles(direction) {
    var out = []
    var i, b, j
    for (i = 0; i < bundleDiffs.length; i++) {
      b = bundleDiffs[i]
      if (b.kind === "plugin") continue
      if (!isPicked("g", b.id)) continue
      if (b.status === "both") {
        if (direction === "apply" && bothPicks["g:" + b.id] !== "repo") continue
        if (direction === "publish" && bothPicks["g:" + b.id] !== "local") continue
      } else if (direction === "apply") {
        if (!(b.status === "added-repo" || b.status === "repo" || b.status === "differs")) continue
      } else if (!(b.status === "added-local" || b.status === "local" || b.status === "differs")) continue
      var list = b.files || []
      for (j = 0; j < list.length; j++) out.push(list[j])
    }
    return out
  }

  function selectedApplyTheme() {
    if (!themeDiff || !isPicked("t", "selected")) return false
    if (themeDiff.status === "both") return bothPicks["t:selected"] === "repo"
    return themeDiff.status === "added-repo" || themeDiff.status === "repo" || themeDiff.status === "differs"
  }

  function selectedPublishTheme() {
    if (!themeDiff || !isPicked("t", "selected")) return false
    if (themeDiff.status === "both") return bothPicks["t:selected"] === "local"
    return themeDiff.status === "added-local" || themeDiff.status === "local" || themeDiff.status === "differs"
  }

  function selectedPublishPlugins() {
    var out = []
    var seen = {}
    var i, b, pid
    for (i = 0; i < bundleDiffs.length; i++) {
      b = bundleDiffs[i]
      if (b.kind !== "plugin" || !isPicked("g", b.id)) continue
      if (b.status === "both") {
        if (bothPicks["g:" + b.id] !== "local") continue
      } else if (!(b.status === "added-local" || b.status === "local" || b.status === "differs")) {
        continue
      }
      pid = b.plugin_id || pluginIdFromBundle(b.id)
      if (pid && !seen[pid]) { seen[pid] = true; out.push(pid) }
    }
    for (i = 0; i < outgoingItems.length; i++) {
      b = outgoingItems[i]
      if (b.kind !== "g" || b.typeLabel !== "Plugin" || !isPicked("g", b.itemId)) continue
      pid = pluginIdFromBundle(b.itemId)
      if (pid && !seen[pid]) { seen[pid] = true; out.push(pid) }
    }
    return out
  }

  function selectSide(kind, id, side) {
    setPick(kind === "f" ? id : (kind + ":" + id), side)
    setPicked(kind, id, true)
  }

  function requestApply() {
    if (unresolvedBoth > 0) {
      lastError = "Pick Keep local or Take repo for each file that changed on both sides."
      activeTab = 1
      return
    }
    if (conflictFiles.length > 0) {
      lastError = "Resolve git merge conflicts before applying."
      activeTab = 1
      return
    }
    if (selectedApplyFiles().length + selectedApplyShortcuts().length + selectedApplyPlugins().length + selectedBundleFiles("apply").length === 0 && !selectedApplyTheme()) {
      lastError = "Check the incoming shortcuts, plugins, or files you want to apply."
      activeTab = 1
      return
    }
    confirmKind = "apply"
  }

  function requestPublish() {
    if (unresolvedBoth > 0) {
      lastError = "Pick Keep local or Take repo for each file that changed on both sides."
      activeTab = 1
      return
    }
    if (conflictFiles.length > 0) {
      lastError = "Resolve git merge conflicts before publishing."
      activeTab = 1
      return
    }
    if (selectedPublishFiles().length + selectedPublishShortcuts().length + selectedPublishPlugins().length + selectedBundleFiles("publish").length === 0 && !selectedPublishTheme() && Number(status.ahead || 0) === 0) {
      lastError = "Check the local shortcuts, plugins, or files you want to publish."
      activeTab = 1
      return
    }
    confirmKind = "publish"
  }

  function confirmCurrent() {
    var kind = confirmKind
    confirmKind = ""
    if (kind === "apply") {
      var files = selectedApplyFiles().concat(selectedBundleFiles("apply"))
      var args = ["apply", "--explicit", "--files", files.join(",")]
      if (includeMachine) args.push("--include-machine")
      var ashort = selectedApplyShortcuts()
      var aplugs = selectedApplyPlugins()
      var ai
      for (ai = 0; ai < ashort.length; ai++) args.push("--shortcut", ashort[ai])
      for (ai = 0; ai < aplugs.length; ai++) args.push("--plugin", aplugs[ai])
      if (selectedApplyTheme()) args.push("--theme")
      run(args)
    } else if (kind === "publish") {
      var pub = selectedPublishFiles().concat(selectedBundleFiles("publish"))
      var pargs = ["publish", "--push", "--explicit", "--files", pub.join(",")]
      if (includeMachine) pargs.push("--include-machine")
      var pshort = selectedPublishShortcuts()
      var pplugs = selectedPublishPlugins()
      var pi
      for (pi = 0; pi < pshort.length; pi++) pargs.push("--shortcut", pshort[pi])
      for (pi = 0; pi < pplugs.length; pi++) pargs.push("--plugin", pplugs[pi])
      if (selectedPublishTheme()) pargs.push("--theme")
      run(pargs)
    } else if (kind === "disconnect") {
      run(["disconnect"])
      repoUrlInput = ""
      editingRepo = false
      bothPicks = ({})
    } else if (kind === "switch-repo") {
      editingRepo = false
      lastError = ""
      var targetUrl = String(repoUrlInput || "").trim()
      run(["connect", "--stdin"], targetUrl)
    } else if (kind === "resync-repo") {
      run(["resync", "--side", "repo"])
    } else if (kind === "resync-local") {
      run(["resync", "--side", "local"])
    } else if (kind === "install-apps") {
      run(["install-apps"])
    } else if (kind === "apply-items") {
      run(["apply", "--explicit"].concat(applySelection.args))
    } else if (kind === "publish-items") {
      run(["publish", "--push", "--explicit"].concat(publishSelection.args))
    } else if (kind === "receive-all") {
      run(["sync", "--yes"])
    } else if (kind === "undo") {
      run(["undo"])
    }
  }

  function toggleCatalogue(id) {
    var next = cloneMap(catPicks)
    next[id] = !next[id]
    catPicks = next
  }

  function toggleCategory(id) {
    var next = cloneMap(openCats)
    next[id] = !next[id]
    openCats = next
  }

  // Apply / Send the ticked catalogue entries, after a confirm that names them.
  function requestCatalogue(direction) {
    var sel = direction === "apply" ? applySelection : publishSelection
    if (conflictFiles.length > 0) {
      lastError = "Resolve the git conflicts at the top of Choose first."
      activeTab = 1
      return
    }
    if (sel.count === 0) {
      lastError = direction === "apply"
        ? "Tick the items you want on this machine in Choose first."
        : "Tick the items you want to send in Choose first."
      activeTab = 1
      return
    }
    confirmKind = direction === "apply" ? "apply-items" : "publish-items"
  }

  function requestReceiveAll() {
    if (firstSync) confirmKind = "receive-all"
    else syncNow()
  }

  function raiseLimit(key, mib) {
    run(["settings", "--set", key + "=" + Math.round(mib)])
  }

  function retryLast() {
    if (lastArgs.length === 0) return
    run(lastArgs, lastStdinData)
  }

  function confirmText() {
    var k = confirmKind
    var sel, list
    if (k === "apply-items" || k === "publish-items") {
      sel = k === "apply-items" ? applySelection : publishSelection
      list = sel.names.slice(0, 8).join(", ") + (sel.names.length > 8 ? ", and " + (sel.names.length - 8) + " more" : "")
      if (k === "apply-items")
        return "Apply " + sel.count + " item" + (sel.count === 1 ? "" : "s") + " (" + Model.formatBytes(sel.bytes) + ") to this machine: " + list
          + ". Nothing else changes. A timestamped backup is written first, and Undo last apply puts it all back."
      return "Send " + sel.count + " item" + (sel.count === 1 ? "" : "s") + " (" + Model.formatBytes(sel.bytes) + ") from this machine to the repo, commit and upload: " + list + "."
    }
    if (k === "receive-all")
      return "First sync on this machine: take every safe item from the repo (configs, themes, shortcuts, AI instructions)? Local copies are overwritten after a backup, and Undo last apply restores them. Plugins, hooks and scripts that run code are included only if they changed in the repo; to choose item by item, cancel and open Choose."
    if (k === "undo")
      return "Undo the last apply? Files it overwrote get their old content back and files it created are removed (unless you edited them since)."
    if (k === "publish")
      return syncState === "empty"
        ? "Seed this private GitHub repo with the checked items from this machine, then push? Keep the repo private so shortcuts, hooks, and scripts are not public."
        : "Copy the checked local shortcuts, plugins, and files into the repo, commit, and push?"
    if (k === "apply")
      return "Apply the checked incoming shortcuts, plugins, and files onto this machine? A timestamped backup is written first."
    if (k === "switch-repo")
      return "Point this machine at a different git repo? Local files are not deleted. The new repo is cloned and checked before anything is applied."
    if (k === "resync-repo")
      return "Make this machine match the git repo? Incoming plugins, shortcuts, theme, and configs overwrite local copies. A timestamped backup is written first. Extra files that exist only on this machine are left in place."
    if (k === "resync-local")
      return "Send every portable item from this machine (Hyprland, shell and bar, terminals, themes with wallpapers, plugins, AI skills and agents, app lists) to the repo, commit and upload? Afterwards you get a list of what was sent and what was left out and why."
    if (k === "install-apps")
      return "Open a terminal and install the applications listed in this sync profile? Your package manager may ask for your password."
    return "Unlink the config repo on this machine? Local files are left as they are."
  }

  function confirmWarning() {
    var k = confirmKind
    if (k === "apply-items") {
      var w = []
      if (applySelection.codeNames.length > 0)
        w.push("These run code on this machine: " + applySelection.codeNames.join(", ") + ".")
      if (applySelection.nothing.length > 0)
        w.push("Already the same here, skipped: " + applySelection.nothing.slice(0, 5).join(", ") + (applySelection.nothing.length > 5 ? "…" : "") + ".")
      return w.join("\n")
    }
    if (k === "publish-items" && publishSelection.nothing.length > 0)
      return "Not on this machine or already in the repo, skipped: " + publishSelection.nothing.slice(0, 5).join(", ") + (publishSelection.nothing.length > 5 ? "…" : "") + "."
    if (k === "apply" || k === "publish") {
      var names = root.selectedRemovals(k)
      if (names.length === 0) return ""
      var where = k === "apply" ? "deleted from this machine" : "deleted from the repo"
      return names.length + (names.length === 1 ? " item" : " items") + " will be " + where + ":\n" + names.slice(0, 8).join(", ") + (names.length > 8 ? ", and " + (names.length - 8) + " more" : "")
    }
    return ""
  }

  function confirmButtonText() {
    switch (confirmKind) {
      case "disconnect": return "Unlink"
      case "switch-repo": return "Switch repo"
      case "resync-repo": return "Take repo"
      case "resync-local": return "Send everything"
      case "install-apps": return "Install apps"
      case "publish": return syncState === "empty" ? "Seed & push" : "Publish"
      case "publish-items": return "Send"
      case "apply-items": return "Apply"
      case "receive-all": return "Take every safe item"
      case "undo": return "Undo"
      default: return "Apply"
    }
  }

  function startEditRepo() {
    repoUrlInput = String((status && status.repo_url) || repoUrlInput || "")
    editingRepo = true
    activeTab = 0
    lastError = ""
  }

  function cancelEditRepo() {
    editingRepo = false
    repoUrlInput = String((status && status.repo_url) || "")
  }

  function saveEditRepo() {
    var url = String(repoUrlInput || "").trim()
    if (!url) {
      lastError = "Paste a git URL or a local path to the config repo."
      return
    }
    var current = String((status && status.repo_url) || "").replace(/\/+$/, "").replace(/\.git$/, "")
    var next = url.replace(/\/+$/, "").replace(/\.git$/, "")
    if (current && (next === current || next === current + ".git" || current === next + ".git")) {
      editingRepo = false
      lastMessage = "Already linked to that repo."
      return
    }
    confirmKind = "switch-repo"
  }

  function pullRemote() {
    run(["pull"])
  }

  // Secondary machines use one safe gesture. Local edits remain a review
  // decision; a clean machine applies the source repository automatically.
  function syncNow() {
    refreshAndApply()
  }

  function setPick(path, side) {
    var next = {}
    var keys = Object.keys(bothPicks)
    for (var i = 0; i < keys.length; i++) next[keys[i]] = bothPicks[keys[i]]
    next[path] = side
    bothPicks = next
  }

  function resolveConflict(path, side) {
    run(["resolve", path, "--side", side])
  }

  function openFile(path, localPath, repoPath) {
    var target = String(localPath || "").trim()
    if (!target) {
      target = String(repoPath || "").trim()
    }
    if (!target) {
      target = String(path || "").trim()
    }
    if (!target) return
    Quickshell.execDetached(["python3", root.scriptPath, "open", target])
  }

  function openTerminal(path, localPath, repoPath) {
    var target = String(localPath || "").trim()
    if (!target) {
      target = String(repoPath || "").trim()
    }
    if (!target) {
      target = String(path || "").trim()
    }
    if (!target) return
    Quickshell.execDetached(["python3", root.scriptPath, "terminal", target])
  }

  function applySnapshot(data) {
    status = data.status || {}
    inspect = data.inspect || null
    diffFiles = (data.diff && data.diff.files) ? data.diff.files : []
    shortcutDiffs = (data.diff && data.diff.shortcuts) ? data.diff.shortcuts : []
    pluginDiffs = (data.diff && data.diff.plugins) ? data.diff.plugins : []
    bundleDiffs = (data.diff && data.diff.bundles) ? data.diff.bundles : []
    themeDiff = (data.diff && data.diff.theme) ? data.diff.theme : null
    catalogue = (data.diff && data.diff.catalogue) ? data.diff.catalogue : ({ entries: [], categories: [] })
    var kept = {}
    var ents = catalogue.entries || []
    for (var ci = 0; ci < ents.length; ci++) {
      var cid = ents[ci].id
      if (catPicks[cid] && (ents[ci].can_apply || ents[ci].can_publish)) kept[cid] = true
    }
    catPicks = kept
    if (data.sync_state && status)
      status = Object.assign({}, status, { sync_state: data.sync_state })
    if (!editingRepo && status.repo_url)
      repoUrlInput = String(status.repo_url)
    Qt.callLater(function() {
      root.seedPicks()
      if (root.openOnChanges && root.hasReviewable) {
        root.activeTab = 1
        root.openOnChanges = false
      } else {
        root.openOnChanges = false
      }
    })
  }

  function run(args, stdinData) {
    if (syncProc.running) {
      pendingArgs = args
      pendingStdin = String(stdinData || "")
      return
    }
    busy = true
    lastError = ""
    lastFailure = null
    progressText = ""
    busySince = Date.now()
    busySeconds = 0
    if (args[0] !== "snapshot" || lastArgs.length === 0 || lastArgs[0] === "snapshot") {
      lastArgs = args
      lastStdinData = String(stdinData || "")
    }
    pendingAction = args[0] || ""
    syncProc.command = ["python3", "-u", root.scriptPath].concat(args)
    syncProc.running = true
    if (stdinData) {
      syncProc.write(String(stdinData) + "\n")
    }
  }

  function handleProgress(line) {
    var raw = String(line || "")
    if (raw.indexOf("@@progress ") !== 0) return
    try {
      var p = JSON.parse(raw.substring(11))
      progressText = String(p.text || "")
    } catch (e) {
    }
  }

  function handleOutput(text) {
    busy = false
    var raw = String(text || "").trim()
    if (!raw) {
      lastError = "The sync helper returned no output."
      return
    }
    if (raw.length > 5 * 1024 * 1024) {
      lastError = "Sync response exceeded maximum buffer size limit (5MB)."
      return
    }
    var data
    try {
      data = JSON.parse(raw)
    } catch (e) {
      lastError = "Could not parse sync helper output."
      return
    }
    progressText = ""
    if (data.report) lastReport = data.report
    if (!data.ok) {
      lastFailure = data
      lastError = String(data.error || "Sync failed.")
      // A linked machine whose refresh failed (repo over a limit, network)
      // stays on the linked view with Retry / Raise limit, not on first-time setup.
      if (data.status && data.status.configured && !configured) status = data.status
      if (data.both) activeTab = 1
      if (data.conflicts && data.conflicts.length > 0) {
        status = Object.assign({}, status, { conflicts: data.conflicts, sync_state: "conflicts", configured: true })
        activeTab = 1
      }
      return
    }
    lastMessage = String(data.message || "")
    if (data.connected)
      editingRepo = false
    if (data.status || data.configured === false || data.disconnected)
      applySnapshot(data)
    if (data.needs_review || data.needs_choice) {
      activeTab = 1
      lastMessage = String(data.message || "Local edits need a decision.")
    }
    if (data.undone) lastReport = null
    if (data.push_error)
      lastError = String(data.push_error)
    if (data.disconnected) {
      status = { configured: false, sync_state: "not-configured" }
      inspect = null
      diffFiles = []
      bothPicks = ({})
      activeTab = 0
    }
  }

  onOpenedChanged: {
    if (opened) {
      confirmKind = ""
      lastError = ""
      openOnChanges = true
      refresh(true)
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    }
  }

  Component.onCompleted: refresh(true)

  Timer {
    interval: 10 * 60 * 1000
    running: true
    repeat: true
    onTriggered: if (!root.busy) root.refresh(true)
  }

  Process {
    id: syncProc
    stdinEnabled: true
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.handleOutput(text)
        if (root.pendingArgs.length > 0) {
          var next = root.pendingArgs
          var nextStdin = root.pendingStdin
          root.pendingArgs = []
          root.pendingStdin = ""
          root.run(next, nextStdin)
        }
      }
    }
    // The helper streams "@@progress {json}" lines on stderr while it works.
    stderr: SplitParser {
      onRead: function(line) { root.handleProgress(line) }
    }
  }

  Timer {
    interval: 1000
    repeat: true
    running: root.busy
    onTriggered: root.busySeconds = Math.floor((Date.now() - root.busySince) / 1000)
  }

  IpcHandler {
    target: "lfdm85.omarchy-sync-mesh"
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refreshAndApply(); return "ok" }
    function setTab(tab: int): void { root.activeTab = tab }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰑐"
    tooltipText: configured
      ? ("Sync Mesh — click to review, right-click to refresh and apply")
      : "Sync Mesh — link your plugin and config repository"
    onPressed: function(b) {
      if (b === Qt.RightButton) root.refreshAndApply()
      else root.toggle()
    }
  }

  Rectangle {
    visible: root.pending && !root.opened
    width: 7
    height: 7
    radius: 4
    color: root.stateColor
    border.width: 1
    border.color: root.bar ? root.bar.background : Commons.Color.background
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.rightMargin: 1
    anchors.topMargin: 3
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(560))
    // Fit the panel to its active content. KeyboardPanel caps this at the
    // available screen height; only then does the single content viewport
    // become scrollable.
    contentHeight: panel.fittedContentHeight(mainCol.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: urlField.activeFocus || root.editingRepo || root.confirmKind !== ""

      onCloseRequested: {
        if (root.confirmKind !== "") root.confirmKind = ""
        else root.close()
      }
      onMoveRequested: function(dx, dy) {
        if (!root.configured) return
        if (dx !== 0) {
          var n = root.tabs.length
          root.activeTab = (root.activeTab + dx + n) % n
        }
      }
      onTextKey: function(t) {
        if (t === "r" || t === "R") root.refresh(true)
        else if (t === "a" || t === "A") root.requestCatalogue("apply")
        else if (t === "p" || t === "P") root.requestCatalogue("publish")
        else if (t === "c" || t === "C") root.reviewChanges()
        else if (t >= "1" && t <= String(root.tabs.length)) root.activeTab = parseInt(t) - 1
      }

      Flickable {
        id: contentScroll
        anchors.fill: parent
        contentWidth: width
        contentHeight: mainCol.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

      Column {
        id: mainCol
        width: contentScroll.width
        spacing: Style.space(12)

        // Hero: the same anatomy as the built-in panels (icon, title, status
        // line in small caps), with refresh as its only trailing control.
        Item {
          id: hero
          width: parent.width
          implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, heroRefresh.implicitHeight)

          Text {
            id: heroIcon
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            text: root.heroIconText
            color: root.stateColor
            font.family: root.fontFamily
            font.pixelSize: Style.font.display
            opacity: root.configured ? 1.0 : 0.5
          }

          PanelActionButton {
            id: heroRefresh
            visible: root.configured
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: "󰑐"
            tooltipText: "Refresh (r)"
            foreground: root.foreground
            hoverColor: root.foreground
            fontFamily: root.fontFamily
            enabled: !root.busy
            onClicked: root.refresh(true)
          }

          Column {
            id: heroLabels
            anchors.left: heroIcon.right
            anchors.leftMargin: Style.heroTitleInset(heroIcon.width)
            anchors.right: heroRefresh.visible ? heroRefresh.left : parent.right
            anchors.rightMargin: heroRefresh.visible ? Style.space(12) : 0
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              textFormat: Text.PlainText
              text: "Sync Mesh"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
              width: parent.width
            }

            Text {
              textFormat: Text.PlainText
              text: root.heroStatus.toUpperCase()
              color: root.busy || root.pending ? root.stateColor : root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
              elide: Text.ElideRight
              width: parent.width
            }
          }
        }

        // What went wrong, and the one or two ways out of it.
        Item {
          visible: root.lastError !== ""
          width: parent.width
          implicitHeight: errorCol.implicitHeight

          Text {
            id: errorIcon
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.top: parent.top
            text: "󰀦"
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          Column {
            id: errorCol
            anchors.left: errorIcon.right
            anchors.leftMargin: Style.space(8)
            anchors.right: parent.right
            spacing: Style.space(8)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.errorShown
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Flow {
              visible: !root.busy && (root.lastArgs.length > 0 || !!(root.lastFailure && root.lastFailure.suggested_mib))
              width: parent.width
              spacing: Style.space(6)

              Button {
                visible: root.lastArgs.length > 0
                text: "Retry"
                iconText: "󰑐"
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                bordered: true
                onClicked: root.retryLast()
              }
              Button {
                visible: !!(root.lastFailure && root.lastFailure.suggested_mib && root.lastFailure.limit)
                text: root.lastFailure && root.lastFailure.suggested_mib
                  ? ("Raise limit to " + Model.formatBytes(Number(root.lastFailure.suggested_mib) * 1048576) + " and retry")
                  : ""
                iconText: "󰁝"
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                bordered: true
                onClicked: {
                  var f = root.lastFailure
                  var again = root.lastArgs
                  var again_stdin = root.lastStdinData
                  root.raiseLimit(String(f.limit), Number(f.suggested_mib))
                  root.pendingArgs = again
                  root.pendingStdin = again_stdin
                }
              }
            }
          }
        }

        // The result of the last action, in one line.
        Item {
          visible: root.lastError === "" && root.lastMessage !== ""
          width: parent.width
          implicitHeight: messageText.implicitHeight

          Text {
            id: messageIcon
            textFormat: Text.PlainText
            anchors.left: parent.left
            anchors.top: parent.top
            text: "󰄬"
            color: root.accent
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
          }

          Text {
            id: messageText
            anchors.left: messageIcon.right
            anchors.leftMargin: Style.space(8)
            anchors.right: parent.right
            textFormat: Text.PlainText
            text: root.lastMessage
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }
        }

        PanelSeparator {
          foreground: root.foreground
        }
        // ---------------- SETUP ----------------
        Item {
          visible: !root.configured
          width: parent.width
          implicitHeight: setupCol.implicitHeight
          height: implicitHeight

          Column {
            id: setupCol
            width: parent.width
            spacing: Style.space(14)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: "Link a private GitHub repo to keep this machine's Omarchy setup in step with your other machines."
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            GuideStep {
              step: "1"
              title: "Create a private repo"
              body: "On github.com/new, name it omarchy-config, set it to Private and leave the extras unticked."
              Flow {
                width: parent.width
                spacing: Style.space(6)
                Button {
                  text: "Open GitHub"
                  iconText: "󰊤"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  bordered: true
                  onClicked: Quickshell.execDetached(["xdg-open", "https://github.com/new"])
                }
                Button {
                  text: "Copy gh auth login"
                  iconText: "󰆏"
                  tooltipText: "The bar cannot ask for a GitHub password. Run this in a terminal, finish the browser login, then connect."
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onClicked: {
                    Quickshell.execDetached(["wl-copy", "gh auth login"])
                    root.lastMessage = "Copied gh auth login. Run it in a terminal, finish the browser login, then connect."
                  }
                }
              }
            }

            GuideStep {
              step: "2"
              title: "Paste its URL"
              body: "HTTPS, SSH or owner/repo. Use the same URL on every machine."
              TextField {
                id: urlField
                width: parent.width
                placeholderText: "https://github.com/you/omarchy-config.git"
                text: root.repoUrlInput
                foreground: root.foreground
                font.family: root.fontFamily
                enabled: !root.busy
                onTextChanged: root.repoUrlInput = text
                onAccepted: root.connectRepo()
                Keys.onPressed: function(event) {
                  if (event.key === Qt.Key_Escape) {
                    keyCatcher.forceActiveFocus()
                    event.accepted = true
                  }
                }
              }
              Flow {
                width: parent.width
                spacing: Style.space(6)
                Button {
                  text: root.busy ? "Connecting…" : "Connect"
                  iconText: "󰓦"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
                  bordered: true
                  onClicked: root.connectRepo()
                }
                Button {
                  text: "Use ~/Github/omarchy-config"
                  tooltipText: "Link the clone you already keep on this machine"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  enabled: !root.busy
                  onClicked: {
                    root.repoUrlInput = Quickshell.env("HOME") + "/Github/omarchy-config"
                    urlField.text = root.repoUrlInput
                  }
                }
              }
            }

            GuideStep {
              step: "3"
              title: "Send or choose"
              body: "First machine: Send this machine. Every other machine: Choose items and apply only what you want. Display layout stays put unless you tick it."
            }
          }
        }

        // ---------------- CONFIGURED TABS ----------------
        Row {
          id: tabRow
          visible: root.configured
          width: parent.width
          spacing: Style.spacing.sm
          readonly property real tabWidth: (width - spacing * (root.tabs.length - 1)) / root.tabs.length

          Repeater {
            model: root.tabs
            Button {
              required property var modelData
              required property int index
              width: tabRow.tabWidth
              iconText: modelData.icon
              text: modelData.name
              tooltipText: "Press " + (index + 1)
              fontSize: Style.font.bodySmall
              foreground: root.foreground
              background: Commons.Color.background
              accent: root.accent
              fontFamily: root.fontFamily
              selected: root.activeTab === index
              bordered: false
              horizontalPadding: Style.spacing.sm
              verticalPadding: Style.space(4)
              onClicked: root.activeTab = index
            }
          }
        }

        Item {
          id: scrollArea
          visible: root.configured
          width: parent.width
          implicitHeight: loader.implicitHeight
          height: implicitHeight

          Loader {
            id: loader
            width: parent.width
            sourceComponent: {
              if (root.activeTab === 1) return tabChangesComp
              return tabOverviewComp
            }
          }
        }
      }
      }

      // Confirm overlay
      Rectangle {
        anchors.fill: parent
        visible: root.confirmKind !== ""
        color: Util.alpha(Commons.Color.background, 0.7)

        MouseArea { anchors.fill: parent; onClicked: root.confirmKind = "" }

        BorderSurface {
          anchors.centerIn: parent
          width: Math.min(parent.width - Style.space(24), Style.space(360))
          implicitHeight: confirmCol.implicitHeight + Style.space(28)
          color: Commons.Color.popups.background
          borderSpec: Border.flat(root.accent, Style.normalBorderWidth)
          radius: Style.cornerRadius
          padding: Style.space(16)

          MouseArea { anchors.fill: parent; onClicked: {} }

          Column {
            id: confirmCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(16)
            anchors.rightMargin: Style.space(16)
            spacing: Style.space(12)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.confirmText()
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              visible: text !== ""
              text: root.confirmWarning()
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            Row {
              spacing: Style.space(8)
              layoutDirection: Qt.RightToLeft
              width: parent.width

              Button {
                text: root.confirmButtonText()
                foreground: root.foreground
                background: Commons.Color.background
                accent: root.accent
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                bordered: true
                selected: true
                onClicked: root.confirmCurrent()
              }
              Button {
                text: "Cancel"
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                onClicked: root.confirmKind = ""
              }
            }
          }
        }
      }
    }
  }

  Component {
    id: tabOverviewComp
    Column {
      width: parent.width
      spacing: Style.space(12)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: root.summaryText
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        wrapMode: Text.WordWrap
      }

      Column {
        width: parent.width
        spacing: Style.space(6)

        Row {
          id: primaryActions
          width: parent.width
          spacing: Style.spacing.sm
          readonly property real actionWidth: (width - spacing * 2) / 3

          Button {
            width: primaryActions.actionWidth
            text: "Choose items"
            iconText: "󰄲"
            tooltipText: "Pick what to apply or send, item by item (c)"
            foreground: root.foreground
            background: Commons.Color.background
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            bordered: true
            selected: root.firstSync || root.alarming
            onClicked: root.reviewChanges()
          }
          Button {
            width: primaryActions.actionWidth
            text: "Receive from repo"
            iconText: "󰇚"
            tooltipText: root.firstSync
              ? "Take every safe item from the repo (asks first on a new machine)"
              : "Apply the repo's updates; stops to ask when this machine changed too"
            foreground: root.foreground
            background: Commons.Color.background
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            bordered: true
            enabled: !root.busy && root.syncState !== "empty"
            onClicked: root.requestReceiveAll()
          }
          Button {
            width: primaryActions.actionWidth
            text: "Send this machine"
            iconText: "󰕒"
            tooltipText: "Send everything portable to the repo, then see what was sent and what was left out"
            foreground: root.foreground
            background: Commons.Color.background
            accent: root.accent
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            bordered: true
            selected: root.syncState === "empty"
            enabled: !root.busy
            onClicked: root.confirmKind = "resync-local"
          }
        }

        Flow {
          width: parent.width
          spacing: Style.space(4)

          Button {
            text: "Set up apps"
            iconText: "󰏖"
            tooltipText: "Install the applications saved in this profile"
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            enabled: !root.busy
            onClicked: root.confirmKind = "install-apps"
          }
          Button {
            visible: !!(root.status && root.status.undo_available)
            text: "Undo last apply"
            iconText: "󰕌"
            tooltipText: "Put back the files the last apply changed, from its backup"
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            enabled: !root.busy
            onClicked: root.confirmKind = "undo"
          }
        }
      }

      // ---- Last send / apply: what moved, and what stayed behind and why.
      Column {
        visible: !!root.lastReport
        width: parent.width
        spacing: Style.space(2)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: {
            var r = root.lastReport
            if (!r) return ""
            var verb = r.direction === "apply" ? "Applied here" : "Sent to the repo"
            return verb + " · " + r.files + (r.files === 1 ? " file" : " files") + " · " + Model.formatBytes(r.bytes)
          }
        }
        Repeater {
          model: root.lastReport ? (root.lastReport.moved || []) : []
          InfoRow {
            required property var modelData
            width: parent.width
            icon: Model.categoryIcon(modelData.category)
            title: String(modelData.title || "")
            detail: Model.itemsLine(modelData.items, 4)
            trailing: Number(modelData.bytes || 0) > 0 ? Model.formatBytes(modelData.bytes) : ""
          }
        }
        Text {
          visible: !!root.lastReport && (root.lastReport.moved || []).length === 0
          width: parent.width
          leftPadding: Style.space(10)
          textFormat: Text.PlainText
          text: "Nothing needed to move."
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        SectionHead {
          visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 0
          topSpace: Style.space(8)
          tone: root.urgent
          text: root.lastReport ? ("Left out · " + root.lastReport.left_out_count) : ""
        }
        Repeater {
          model: root.lastReport ? (root.lastReport.left_out || []).slice(0, 8) : []
          InfoRow {
            required property var modelData
            width: parent.width
            icon: "󰜺"
            iconColor: root.dim
            title: String(modelData.path || "")
            titleElide: Text.ElideMiddle
            detail: String(modelData.reason || "")
          }
        }
        Text {
          visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 8
          width: parent.width
          leftPadding: Style.space(10)
          textFormat: Text.PlainText
          text: root.lastReport ? ("+" + (Number(root.lastReport.left_out_count) - 8) + " more") : ""
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }

      // ---- Storage and limits.
      Column {
        visible: !!(root.status && root.status.storage)
        width: parent.width
        spacing: Style.space(4)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: "Storage"
          action: Component {
            Button {
              visible: !!(root.status.storage && root.status.storage.near_limit)
              text: "Raise limit"
              iconText: "󰁝"
              tooltipText: "Double the clone limit"
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              verticalPadding: Style.space(2)
              enabled: !root.busy
              onClicked: {
                var lim = (root.status.storage && root.status.storage.limits) || {}
                root.raiseLimit("max_clone_mib", Number(lim.max_clone_mib || 8192) * 2)
              }
            }
          }
        }
        TablePair {
          label: "Repo files"
          value: Model.formatBytes((root.status.storage || {}).worktree_bytes)
        }
        TablePair {
          label: "History"
          value: {
            var s = root.status.storage || {}
            return Model.formatBytes(s.history_bytes) + (s.partial_clone ? " · slim copy, old versions stay on the server" : "")
          }
        }
        TablePair {
          label: "Limits"
          tone: (root.status.storage && root.status.storage.near_limit) ? root.urgent : root.foreground
          value: {
            var lim = (root.status.storage || {}).limits || {}
            return "clone " + Model.formatBytes(Number(lim.max_clone_mib || 0) * 1048576)
              + " · each apply or send " + Model.formatBytes(Number(lim.max_operation_mib || 0) * 1048576)
              + " · each file " + Number(lim.max_file_mib || 0) + " MB"
          }
        }
        TablePair {
          visible: Number((root.status.storage || {}).cleaned_bytes || 0) > 0
          label: "Cleaned"
          value: Model.formatBytes((root.status.storage || {}).cleaned_bytes) + " left by an interrupted download"
        }
      }

      // ---- The linked repo.
      Column {
        width: parent.width
        spacing: Style.space(4)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: "Repo"
          action: Component {
            PanelActionButton {
              visible: !root.editingRepo
              iconText: "󰏫"
              tooltipText: "Use a different git repo"
              foreground: root.foreground
              hoverColor: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              onClicked: root.startEditRepo()
            }
          }
        }

        TablePair {
          visible: !root.editingRepo
          label: "Remote"
          value: String(root.status.repo_url || "—")
          valueElide: Text.ElideMiddle
        }

        Column {
          visible: root.editingRepo
          width: parent.width
          spacing: Style.space(8)
          onVisibleChanged: if (visible) repoEditField.forceActiveFocus()

          TextField {
            id: repoEditField
            width: parent.width
            placeholderText: "https://github.com/you/omarchy-config.git"
            text: root.repoUrlInput
            foreground: root.foreground
            font.family: root.fontFamily
            enabled: !root.busy
            onTextChanged: root.repoUrlInput = text
            onAccepted: root.saveEditRepo()
          }
          Text {
            width: parent.width
            textFormat: Text.PlainText
            text: "HTTPS, SSH, owner/repo or a local path. An empty private repo can be seeded from this machine."
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
          Row {
            spacing: Style.space(6)
            Button {
              text: root.busy ? "Switching…" : "Save"
              bordered: true
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
              onClicked: root.saveEditRepo()
            }
            Button {
              text: "Cancel"
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              enabled: !root.busy
              onClicked: root.cancelEditRepo()
            }
          }
        }

        TablePair { label: "Branch"; value: String((root.status.branch || "—") + (root.status.head ? " @ " + root.status.head : "")) }
        TablePair {
          label: "Source commit"
          value: {
            var when = root.status.remote_committed_at || root.status.head_committed_at
            var commit = root.status.remote_head || root.status.head || "—"
            return commit + " · " + Model.relativeAgo(when)
          }
        }
        TablePair { label: "Ahead / behind"; value: String(root.status.ahead || 0) + " / " + String(root.status.behind || 0) }
        TablePair { label: "Last apply"; value: Model.relativeAgo(root.status.last_apply_at) }
        TablePair { label: "Last send"; value: Model.relativeAgo(root.status.last_publish_at) }
        TablePair {
          label: "Theme"
          value: {
            if (!root.inspect || !root.inspect.theme) return "—"
            var t = root.inspect.theme
            var name = t.display || t.slug || "—"
            return t.custom ? (name + " (custom overlay)") : name
          }
        }
        TablePair { label: "Bar position"; value: root.inspect && root.inspect.bar ? String(root.inspect.bar.position || "—") : "—" }
        TablePair {
          label: "Idle lock"
          value: root.inspect && root.inspect.idle && root.inspect.idle.lock
            ? (Number(root.inspect.idle.lock) / 60) + " min"
            : "—"
        }
        TablePair { label: "Version"; value: "Sync Mesh " + String((root.status && root.status.plugin_version) || "1.4.0") }
        TablePair {
          visible: !!(root.status && root.status.fetch_error)
          label: "Fetch"
          tone: root.urgent
          value: String(root.status.fetch_error || "")
        }
      }
    }
  }
  Component {
    id: tabChangesComp
    Column {
      width: parent.width
      spacing: Style.space(10)

      Flow {
        width: parent.width
        spacing: Style.spacing.sm

        Button {
          text: "Apply to this machine · " + root.applySelection.count
          iconText: "󰇚"
          tooltipText: "Apply the ticked items here (a). A backup is made first."
          foreground: root.foreground
          background: Commons.Color.background
          accent: root.accent
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          bordered: true
          selected: root.applySelection.count > 0
          enabled: !root.busy && root.applySelection.count > 0
          onClicked: root.requestCatalogue("apply")
        }
        Button {
          text: "Send to repo · " + root.publishSelection.count
          iconText: "󰕒"
          tooltipText: "Send the ticked items from this machine to the repo (p)"
          foreground: root.foreground
          background: Commons.Color.background
          accent: root.accent
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          bordered: true
          enabled: !root.busy && root.publishSelection.count > 0
          onClicked: root.requestCatalogue("publish")
        }
        Button {
          visible: Model.pickedCount(root.catalogueEntries, root.catPicks) > 0
          text: "Untick all"
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          onClicked: root.catPicks = ({})
        }
      }

      Item {
        width: parent.width
        implicitHeight: Math.max(chooseHint.implicitHeight, sameSwitch.implicitHeight)

        Text {
          id: chooseHint
          anchors.left: parent.left
          anchors.right: sameLabel.left
          anchors.rightMargin: Style.space(10)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: "Only ticked items change."
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
        Text {
          id: sameLabel
          anchors.right: sameSwitch.left
          anchors.rightMargin: Style.space(4)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: "Show unchanged"
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
        ToggleSwitch {
          id: sameSwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          checked: root.showSame
          foreground: root.foreground
          accent: root.accent
          onToggled: root.showSame = !root.showSame
        }
      }

      Column {
        visible: root.conflictFiles.length > 0
        width: parent.width
        spacing: Style.space(2)
        SectionHead { text: "Git conflicts · pick a side"; tone: root.urgent }
        Repeater {
          model: root.conflictFiles
          FileRow {
            required property var modelData
            width: parent.width
            pathLabel: String(modelData)
            summary: "Unmerged path"
            statusLabel: "Conflict"
            extra: conflictButtons
            property Component conflictButtons: Row {
              spacing: Style.space(4)
              Button {
                text: "Keep local"
                fontSize: Style.font.caption
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.resolveConflict(String(modelData), "ours")
              }
              Button {
                text: "Take incoming"
                fontSize: Style.font.caption
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.resolveConflict(String(modelData), "theirs")
              }
            }
          }
        }
      }

      Text {
        visible: root.catalogueEntries.length === 0
        width: parent.width
        topPadding: Style.space(8)
        bottomPadding: Style.space(8)
        textFormat: Text.PlainText
        text: root.busy ? "Reading the repo…" : "Nothing to list yet. Press r to refresh."
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        horizontalAlignment: Text.AlignHCenter
      }

      Column {
        width: parent.width
        spacing: Style.space(2)

        Repeater {
          model: root.catalogueCategories
          Column {
            id: catBlock
            required property var modelData
            readonly property var rows: Model.entriesForCategory(root.catalogueEntries, modelData.id, root.showSame)
            readonly property bool expanded: !!root.openCats[modelData.id]
            readonly property int picked: { var _ = root.catPicks; return Model.pickedCount(rows, root.catPicks) }
            visible: rows.length > 0
            width: parent.width
            spacing: Style.space(2)

            CursorSurface {
              id: catHeadSurface
              width: parent.width
              implicitHeight: catHead.implicitHeight + Style.space(12)
              hasCursor: catHeadMa.containsMouse
              foreground: root.foreground
              accent: root.accent

              MouseArea {
                id: catHeadMa
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.toggleCategory(catBlock.modelData.id)
              }

              Item {
                id: catHead
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(4)
                implicitHeight: Math.max(catTitleCol.implicitHeight, catTickBtn.implicitHeight)

                Text {
                  id: catChevron
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(14)
                  textFormat: Text.PlainText
                  text: catBlock.expanded ? "󰅀" : "󰅂"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.bodySmall
                }
                Text {
                  id: catIcon
                  anchors.left: catChevron.right
                  anchors.leftMargin: Style.space(4)
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(22)
                  textFormat: Text.PlainText
                  text: Model.categoryIcon(catBlock.modelData.id)
                  color: catBlock.picked > 0 ? root.accent : root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.heading
                }
                Column {
                  id: catTitleCol
                  anchors.left: catIcon.right
                  anchors.leftMargin: Style.space(6)
                  anchors.right: catTickBtn.left
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)
                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: catBlock.modelData.title
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                    elide: Text.ElideRight
                  }
                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: Model.categorySummary(catBlock.modelData, catBlock.picked)
                    color: catBlock.picked > 0 ? root.accent : root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }
                Button {
                  id: catTickBtn
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  visible: catBlock.modelData.to_apply > 0
                  text: "Tick all"
                  tooltipText: "Tick everything here that can be applied"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.caption
                  onClicked: {
                    root.catPicks = Model.pickCategory(root.catalogueEntries, root.catPicks, catBlock.modelData.id, "apply", true)
                    if (!catBlock.expanded) root.toggleCategory(catBlock.modelData.id)
                  }
                }
              }
            }

            Repeater {
              model: catBlock.expanded ? catBlock.rows : []
              CatalogueRow {
                required property var modelData
                width: catBlock.width
                entry: modelData
              }
            }
          }
        }
      }

      Item {
        visible: root.hiddenCount > 0
        width: parent.width
        implicitHeight: Math.max(hiddenText.implicitHeight, unhideBtn.implicitHeight)
        Text {
          id: hiddenText
          anchors.left: parent.left
          anchors.right: unhideBtn.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: root.hiddenCount + (root.hiddenCount === 1 ? " item is" : " items are") + " on your ignore list and never synced on their own."
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }
        Button {
          id: unhideBtn
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          text: "Unhide all"
          iconText: "󰈈"
          fontSize: Style.font.caption
          foreground: root.foreground
          fontFamily: root.fontFamily
          enabled: !root.busy
          onClicked: root.unhideAll()
        }
      }
    }
  }

  // One item of the catalogue: tick, name and what it holds, and how it
  // compares with this machine. Ticked rows take the shell's selected fill.
  component CatalogueRow: CursorSurface {
    id: rowRoot
    property var entry: ({})
    readonly property bool picked: !!root.catPicks[String(entry.id || "")]
    readonly property bool actionable: !!(entry.can_apply || entry.can_publish)
    readonly property string entryState: String(entry.state || "")
    readonly property color stateTone: Model.stateTone(entryState) === "accent" ? root.accent
      : (Model.stateTone(entryState) === "urgent" ? root.urgent
      : (Model.stateTone(entryState) === "foreground" ? root.foreground : root.dim))
    implicitHeight: rowContent.implicitHeight + Style.space(12)
    hasCursor: rowMa.containsMouse && actionable
    current: picked
    foreground: root.foreground
    accent: root.accent

    MouseArea {
      id: rowMa
      anchors.fill: parent
      hoverEnabled: true
      enabled: rowRoot.actionable
      cursorShape: rowRoot.actionable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.toggleCatalogue(String(rowRoot.entry.id || ""))
    }

    Item {
      id: rowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(26)
      anchors.rightMargin: Style.space(10)
      implicitHeight: Math.max(tick.implicitHeight, info.implicitHeight)

      Text {
        id: tick
        anchors.left: parent.left
        anchors.top: parent.top
        textFormat: Text.PlainText
        text: rowRoot.picked ? "󰄵" : "󰄱"
        color: rowRoot.picked ? root.accent : root.dim
        opacity: rowRoot.actionable ? 1 : 0.35
        font.family: root.fontFamily
        font.pixelSize: Style.font.heading
      }

      Text {
        id: stateLabel
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.topMargin: Style.space(2)
        textFormat: Text.PlainText
        text: Model.catalogueStateShort(rowRoot.entryState).toUpperCase()
        color: rowRoot.stateTone
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.0
      }

      Column {
        id: info
        anchors.left: tick.right
        anchors.leftMargin: Style.space(8)
        anchors.right: stateLabel.left
        anchors.rightMargin: Style.space(10)
        anchors.top: parent.top
        spacing: Style.space(1)

        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: String(rowRoot.entry.name || rowRoot.entry.id || "")
          color: root.foreground
          opacity: rowRoot.actionable ? 1 : 0.6
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }
        Text {
          visible: text !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: String(rowRoot.entry.detail || "")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
        Text {
          visible: !!rowRoot.entry.runs_code && !!rowRoot.entry.can_apply
          width: parent.width
          textFormat: Text.PlainText
          text: "󰅩  Runs code here. Apply only if you trust it."
          color: root.urgent
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }
    }
  }
  // A numbered setup step; controls declared inside sit under its text.
  component GuideStep: Item {
    property string step: ""
    property string title: ""
    property string body: ""
    default property alias content: stepExtra.children
    width: parent ? parent.width : 100
    implicitHeight: stepCol.implicitHeight

    Text {
      id: stepNumber
      anchors.left: parent.left
      anchors.top: parent.top
      width: Style.space(22)
      textFormat: Text.PlainText
      text: step
      color: root.accent
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
      font.bold: true
    }

    Column {
      id: stepCol
      anchors.left: stepNumber.right
      anchors.leftMargin: Style.space(6)
      anchors.right: parent.right
      spacing: Style.space(4)
      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: body
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
      }
      Column {
        id: stepExtra
        width: parent.width
        spacing: Style.space(8)
        topPadding: children.length > 0 ? Style.space(4) : 0
      }
    }
  }

  // Section header in the shell's small-caps style, with an optional
  // trailing control.
  component SectionHead: Item {
    property string text: ""
    property color tone: root.dim
    property real topSpace: 0
    property Component action: null
    width: parent ? parent.width : 100
    implicitHeight: Math.max(headText.implicitHeight, actionLoader.item && actionLoader.item.visible ? actionLoader.implicitHeight : 0) + topSpace + Style.space(4)

    PanelSectionHeader {
      id: headText
      anchors.left: parent.left
      anchors.right: actionLoader.left
      anchors.rightMargin: Style.space(8)
      anchors.bottom: parent.bottom
      anchors.bottomMargin: Style.space(4)
      text: parent.text.toUpperCase()
      foreground: root.foreground
      fontFamily: root.fontFamily
      color: parent.tone
      font.letterSpacing: 1.2
      elide: Text.ElideRight
    }
    Loader {
      id: actionLoader
      anchors.right: parent.right
      anchors.verticalCenter: headText.verticalCenter
      sourceComponent: parent.action
    }
  }

  // A read-only line in a report: icon, title, one line of detail, and an
  // optional figure on the trailing edge.
  component InfoRow: Item {
    property string icon: ""
    property color iconColor: root.foreground
    property string title: ""
    property int titleElide: Text.ElideRight
    property string detail: ""
    property string trailing: ""
    implicitHeight: Math.max(infoIcon.implicitHeight, infoCol.implicitHeight) + Style.space(8)

    Text {
      id: infoIcon
      anchors.left: parent.left
      anchors.leftMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(22)
      textFormat: Text.PlainText
      text: icon
      color: iconColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.heading
    }
    Text {
      id: infoTrailing
      anchors.right: parent.right
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: trailing
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
    }
    Column {
      id: infoCol
      anchors.left: infoIcon.right
      anchors.leftMargin: Style.space(6)
      anchors.right: infoTrailing.left
      anchors.rightMargin: Style.space(10)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(1)
      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        elide: titleElide
      }
      Text {
        visible: text !== ""
        width: parent.width
        textFormat: Text.PlainText
        text: detail
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
        maximumLineCount: 2
        elide: Text.ElideRight
      }
    }
  }

  component FileRow: CursorSurface {
    id: fileRowRoot
    property string pathLabel: ""
    property string localPath: ""
    property string repoPath: ""
    property string summary: ""
    property string statusLabel: ""
    property Component extra: Item { width: 0; height: 1 }
    property bool clickable: true
    width: parent ? parent.width : 100
    implicitHeight: Math.max(fileCol.implicitHeight, extraLoader.implicitHeight, actionButtons.implicitHeight) + Style.space(10)
    hasCursor: fileRowMa.containsMouse
    foreground: root.foreground
    accent: root.accent

    MouseArea {
      id: fileRowMa
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
    }

    Row {
      anchors.fill: parent
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(6)
      spacing: Style.space(6)

      Column {
        id: fileCol
        width: parent.width - (extraLoader.item ? extraLoader.width + parent.spacing : 0) - (fileRowRoot.clickable ? actionButtons.width + parent.spacing : 0)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(1)
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: fileRowRoot.pathLabel
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          elide: Text.ElideMiddle
        }
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: fileRowRoot.summary + (fileRowRoot.statusLabel ? " · " + fileRowRoot.statusLabel : "")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Loader {
        id: extraLoader
        anchors.verticalCenter: parent.verticalCenter
        sourceComponent: fileRowRoot.extra
      }

      Row {
        id: actionButtons
        visible: fileRowRoot.clickable
        spacing: Style.space(2)
        anchors.verticalCenter: parent.verticalCenter

        PanelActionButton {
          iconText: "󰉋"
          tooltipText: "Open in the file manager"
          foreground: root.foreground
          hoverColor: root.accent
          fontFamily: root.fontFamily
          onClicked: root.openFile(fileRowRoot.pathLabel, fileRowRoot.localPath, fileRowRoot.repoPath)
        }
        PanelActionButton {
          iconText: "󰞷"
          tooltipText: "Open a terminal here"
          foreground: root.foreground
          hoverColor: root.accent
          fontFamily: root.fontFamily
          onClicked: root.openTerminal(fileRowRoot.pathLabel, fileRowRoot.localPath, fileRowRoot.repoPath)
        }
      }
    }
  }

  component TablePair: Item {
    property string label: ""
    property string value: ""
    property color tone: root.foreground
    property int valueElide: Text.ElideNone
    width: parent ? parent.width : 100
    implicitHeight: Math.max(pairLabel.implicitHeight, pairVal.implicitHeight)
    Text {
      id: pairLabel
      textFormat: Text.PlainText
      text: label
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.left: parent.left
      anchors.leftMargin: Style.space(8)
      anchors.top: parent.top
      width: Math.min(Style.space(120), parent.width * 0.3)
      elide: Text.ElideRight
    }
    Text {
      id: pairVal
      textFormat: Text.PlainText
      text: value
      color: tone
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.left: pairLabel.right
      anchors.leftMargin: Style.space(8)
      anchors.right: parent.right
      anchors.rightMargin: Style.space(8)
      wrapMode: valueElide === Text.ElideNone ? Text.WordWrap : Text.NoWrap
      elide: valueElide
    }
  }
}
