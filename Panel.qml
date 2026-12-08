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
  readonly property color dim: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.65)
  readonly property color cardBg: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.05)
  readonly property color cardBorder: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.12)
  // Derived surfaces keep the panel legible across every Omarchy theme.
  readonly property color accentSoft: Qt.rgba(accent.r, accent.g, accent.b, 0.16)
  readonly property color accentGlow: Qt.rgba(accent.r, accent.g, accent.b, 0.07)
  readonly property color stateSoft: Qt.rgba(stateColor.r, stateColor.g, stateColor.b, 0.16)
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
        spacing: Style.space(10)

        Item {
          width: parent.width
          implicitHeight: Math.max(Style.space(62), heroInfo.implicitHeight + Style.space(20))
          clip: true

          Rectangle {
            anchors.fill: parent
            radius: Style.cornerRadius
            color: root.cardBg
            border.width: 1
            border.color: root.cardBorder
          }

          Column {
            id: heroInfo
            anchors.left: parent.left
            anchors.leftMargin: Style.space(16)
            anchors.right: parent.right
            anchors.rightMargin: Style.space(16)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              textFormat: Text.PlainText
              text: "Omarchy Sync Mesh"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
            }

            Text {
              visible: true
              textFormat: Text.PlainText
              text: {
                var ahead = Number((root.status && root.status.ahead) || 0)
                var behind = Number((root.status && root.status.behind) || 0)
                if (!root.configured) return "PLUGIN & CONFIG ORCHESTRATION"
                return ahead === 0 && behind === 0
                  ? ("CONNECTED • " + Model.repoName(root.status.repo_url))
                  : (ahead + " outbound  •  " + behind + " inbound")
              }
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
            }

            Text {
              visible: !root.configured || root.busy
              textFormat: Text.PlainText
              text: !root.configured
                ? "Connect a repository to activate the mesh"
                : ((root.progressText || (root.pendingAction === "connect" ? "Downloading the config repo…" : "Working…"))
                  + (root.busySeconds >= 3 ? "  (" + root.busySeconds + " s)" : ""))
              color: root.stateColor
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: parent.width
              horizontalAlignment: Text.AlignHCenter
            }
          }

        }

        Text {
          visible: root.lastError !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: root.lastError
          color: root.urgent
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
          horizontalAlignment: Text.AlignHCenter
        }

        Row {
          visible: root.lastError !== "" && !root.busy && (root.lastArgs.length > 0 || !!(root.lastFailure && root.lastFailure.suggested_mib))
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: Style.space(8)
          Button {
            visible: root.lastArgs.length > 0
            text: "Retry"
            iconText: "󰑐"
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.caption
            bordered: true
            onClicked: root.retryLast()
          }
          Button {
            visible: !!(root.lastFailure && root.lastFailure.suggested_mib && root.lastFailure.limit)
            text: root.lastFailure && root.lastFailure.suggested_mib
              ? ("Raise limit to " + Model.formatBytes(Number(root.lastFailure.suggested_mib) * 1048576) + " and retry")
              : ""
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.caption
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

        Text {
          visible: root.lastError === "" && root.lastMessage !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: root.lastMessage
          color: root.accent
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
          horizontalAlignment: Text.AlignHCenter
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
            spacing: Style.space(12)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: "First time: create a private GitHub repo for your Omarchy configs, then paste its URL here. The plugin will not make that repo public."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            GuideStep {
              step: "1"
              title: "Create a private GitHub repo"
              body: "github.com/new → name it omarchy-config → visibility Private → leave README / .gitignore / license unchecked → Create repository. Private keeps shortcuts, hooks, and scripts off the public internet."
            }

            Row {
              spacing: Style.space(8)
              Button {
                text: "Open GitHub"
                iconText: "󰊤"
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                onClicked: Quickshell.execDetached(["xdg-open", "https://github.com/new"])
              }
              Button {
                text: "Copy gh auth login"
                tooltipText: "The plugin cannot ask for a GitHub password (that would freeze the bar). Paste this in a terminal, finish the browser login, then Connect."
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: {
                  Quickshell.execDetached(["wl-copy", "gh auth login"])
                  root.lastMessage = "Copied gh auth login — run it in a terminal, finish the browser login, then come back and Connect."
                }
              }
            }

            GuideStep {
              step: "2"
              title: "Paste the repo URL"
              body: "HTTPS (https://github.com/you/omarchy-config.git), SSH, or owner/repo. An empty private repo is what you want on the first machine. On the next machine, paste this same URL and Apply."
            }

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

            Row {
              spacing: Style.space(8)
              Button {
                text: root.busy ? "Connecting…" : "Connect repo"
                iconText: "󰓦"
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
                bordered: true
                onClicked: root.connectRepo()
              }
              Button {
                text: "Use this machine's clone"
                tooltipText: "If you already keep configs in ~/Github/omarchy-config"
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.busy
                onClicked: {
                  root.repoUrlInput = Quickshell.env("HOME") + "/Github/omarchy-config"
                  urlField.text = root.repoUrlInput
                }
              }
            }

            GuideStep {
              step: "3"
              title: "Review, then Send this machine"
              body: "Empty repo: the tabs show this machine. Publish seeds GitHub (still private). Next machine: Connect the same URL and press Apply. Display layout is skipped unless you opt in."
            }
          }
        }

        // ---------------- CONFIGURED TABS ----------------
        Row {
          id: tabRow
          visible: root.configured
          width: parent.width
          spacing: Style.space(4)
          readonly property real tabWidth: (width - spacing * (root.tabs.length - 1)) / root.tabs.length

          Repeater {
            model: root.tabs
            Button {
              required property var modelData
              required property int index
              width: tabRow.tabWidth
              iconText: modelData.icon
              text: modelData.name
              fontSize: Style.font.caption
              foreground: root.foreground
              fontFamily: root.fontFamily
              selected: root.activeTab === index
              bordered: true
              horizontalPadding: Style.space(2)
              verticalPadding: Style.space(5)
              onClicked: root.activeTab = index
            }
          }
        }

        PanelSeparator {
          visible: root.configured
          foreground: root.foreground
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
        color: Qt.rgba(0, 0, 0, 0.45)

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
              font.pixelSize: Style.font.body
              wrapMode: Text.WordWrap
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              visible: text !== ""
              text: root.confirmWarning()
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.WordWrap
            }

            Row {
              spacing: Style.space(8)
              layoutDirection: Qt.RightToLeft
              width: parent.width

              Button {
                text: root.confirmButtonText()
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                onClicked: root.confirmCurrent()
              }
              Button {
                text: "Cancel"
                foreground: root.foreground
                fontFamily: root.fontFamily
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
        text: {
          if (root.busy) return "Working… you can close this panel; the result shows here when it is done."
          if (root.syncState === "error") return "Sync Mesh could not read the repo this time (see the message above). Nothing on this machine was changed."
          if (root.syncState === "invalid") return "The linked repo does not look like an Omarchy config repo. Check the URL with Edit next to Remote."
          if (root.syncState === "conflicts") return "Git could not merge automatically. Open Choose and pick a side for each conflicted file."
          if (root.syncState === "empty") return "The repo is empty. Send this machine seeds it with everything portable; afterwards you see what was sent and what was left out."
          if (root.firstSync) return "First time on this machine: open Choose items to see every plugin, theme, skill and setting in the repo and pick what to apply. Nothing changes until you confirm."
          if (root.alarming) return "This machine and the repository both changed. Open Choose items to decide what to keep."
          if (root.catCounts.receive + root.catCounts.send > 0) return "The repo has " + root.catCounts.receive + " item" + (root.catCounts.receive === 1 ? "" : "s") + " for this machine; this machine has " + root.catCounts.send + " to send. Open Choose items to pick them."
          var commit = root.status.remote_head || root.status.head || "current commit"
          return "Up to date with the source repository (" + commit + ")."
        }
        color: root.stateColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        wrapMode: Text.WordWrap
      }

      Row {
        width: parent.width
        spacing: Style.space(8)
        readonly property real pillW: (width - spacing * 3) / 4

        QuickPill {
          width: parent.pillW
          icon: "󰌌"
          label: "Shortcuts"
          value: root.inspect && root.inspect.shortcuts ? String(root.inspect.shortcuts.length) : "—"
        }
        QuickPill {
          width: parent.pillW
          icon: "󰐱"
          label: "Plugins"
          value: root.inspect && root.inspect.plugins ? String(root.inspect.plugins.length) : "—"
        }
        QuickPill {
          width: parent.pillW
          icon: "󰅧"
          label: "To receive"
          value: String(root.catCounts.receive)
          highlightColor: root.catCounts.receive > 0 ? root.accent : root.foreground
        }
        QuickPill {
          width: parent.pillW
          icon: "󰈸"
          label: "To send"
          value: String(root.catCounts.send)
          highlightColor: root.catCounts.send > 0 ? root.accent : root.foreground
        }
      }

      Grid {
        id: primaryActions
        width: parent.width
        columns: 3
        spacing: Style.space(8)
        readonly property real actionWidth: (width - spacing * 2) / 3

        Button {
          width: primaryActions.actionWidth
          text: "Choose items"
          iconText: "󰦓"
          tooltipText: "See everything in the repo item by item and pick what to apply or send (c)"
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          selected: root.firstSync
          onClicked: root.reviewChanges()
        }
        Button {
          width: primaryActions.actionWidth
          text: "Receive from repo"
          iconText: "󰑐"
          tooltipText: root.firstSync
            ? "Take every safe item from the repo (asks first on a new machine)"
            : "Fetch the repo and apply its updates; stops to ask when this machine changed too"
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          enabled: !root.busy && root.syncState !== "empty"
          onClicked: root.requestReceiveAll()
        }
        Button {
          width: primaryActions.actionWidth
          text: "Send this machine"
          iconText: "󰓂"
          tooltipText: "Send everything portable from this machine to the repo, then see what was sent and what was left out"
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          enabled: !root.busy
          onClicked: root.confirmKind = "resync-local"
        }
        Button {
          width: primaryActions.actionWidth
          text: "Set up apps"
          iconText: "󰏖"
          tooltipText: "Install applications saved in this profile"
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          enabled: !root.busy
          onClicked: root.confirmKind = "install-apps"
        }
        Button {
          width: primaryActions.actionWidth
          visible: !!(root.status && root.status.undo_available)
          text: "Undo last apply"
          iconText: "󰕌"
          tooltipText: "Put back the files the last apply changed, from its backup"
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          enabled: !root.busy
          onClicked: root.confirmKind = "undo"
        }
      }

      CardBox {
        visible: !!root.lastReport
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: {
            var r = root.lastReport
            if (!r) return ""
            var verb = r.direction === "apply" ? "APPLIED TO THIS MACHINE" : "SENT TO THE REPO"
            return verb + " · " + r.files + " file" + (r.files === 1 ? "" : "s") + " · " + Model.formatBytes(r.bytes)
          }
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
          wrapMode: Text.WordWrap
        }
        Repeater {
          model: Model.reportLines(root.lastReport)
          Text {
            required property var modelData
            width: parent.width
            textFormat: Text.PlainText
            text: "• " + String(modelData)
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
        Text {
          visible: !!root.lastReport && Number(root.lastReport.files || 0) === 0 && (root.lastReport.moved || []).length === 0
          width: parent.width
          textFormat: Text.PlainText
          text: "Nothing needed to move: both sides already match."
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }
        Text {
          visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 0
          width: parent.width
          textFormat: Text.PlainText
          text: root.lastReport ? ("LEFT OUT (" + root.lastReport.left_out_count + ") AND WHY") : ""
          color: root.urgent
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }
        Repeater {
          model: Model.leftOutLines(root.lastReport, 8)
          Text {
            required property var modelData
            width: parent.width
            textFormat: Text.PlainText
            text: "• " + String(modelData)
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
      }

      CardBox {
        visible: !!(root.status && root.status.storage)
        Item {
          width: parent.width
          implicitHeight: Math.max(storageText.implicitHeight, raiseBtn.implicitHeight)
          Text {
            id: storageText
            anchors.left: parent.left
            anchors.right: raiseBtn.left
            anchors.rightMargin: Style.space(8)
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: {
              var s = root.status.storage || {}
              var lim = s.limits || {}
              return "Storage: repo files " + Model.formatBytes(s.worktree_bytes)
                + " · history " + Model.formatBytes(s.history_bytes)
                + (s.partial_clone ? " (slim copy: old file versions stay on the server)" : "")
                + "\nLimits: clone " + Model.formatBytes(Number(lim.max_clone_mib || 0) * 1048576)
                + " · per apply/send " + Model.formatBytes(Number(lim.max_operation_mib || 0) * 1048576)
                + " · per file " + Number(lim.max_file_mib || 0) + " MB"
                + (Number(s.cleaned_bytes || 0) > 0 ? "\nCleaned " + Model.formatBytes(s.cleaned_bytes) + " left behind by an interrupted download." : "")
            }
            color: (root.status.storage && root.status.storage.near_limit) ? root.urgent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
          Button {
            id: raiseBtn
            visible: !!(root.status.storage && root.status.storage.near_limit)
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: "Raise limit"
            fontSize: Style.font.caption
            foreground: root.foreground
            fontFamily: root.fontFamily
            bordered: true
            enabled: !root.busy
            onClicked: {
              var lim = (root.status.storage && root.status.storage.limits) || {}
              root.raiseLimit("max_clone_mib", Number(lim.max_clone_mib || 8192) * 2)
            }
          }
        }
      }

      CardBox {
        Column {
          width: parent.width
          spacing: Style.space(6)

          Item {
            width: parent.width
            implicitHeight: Math.max(remoteLabel.implicitHeight, remoteVal.implicitHeight, editRepoBtn.implicitHeight)
            visible: !root.editingRepo

            Text {
              id: remoteLabel
              textFormat: Text.PlainText
              text: "Remote"
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              width: Math.min(Style.space(140), parent.width * 0.28)
            }
            Text {
              id: remoteVal
              textFormat: Text.PlainText
              text: String(root.status.repo_url || "—")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              elide: Text.ElideMiddle
              anchors.left: remoteLabel.right
              anchors.leftMargin: Style.space(8)
              anchors.right: editRepoBtn.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
            }
            Button {
              id: editRepoBtn
              text: "Edit"
              tooltipText: "Use a different git repo"
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.caption
              enabled: !root.busy
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              onClicked: root.startEditRepo()
            }
          }

          Column {
            visible: root.editingRepo
            width: parent.width
            spacing: Style.space(8)
            onVisibleChanged: if (visible) repoEditField.forceActiveFocus()

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: "Git repo"
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
            }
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
              text: "HTTPS, SSH, owner/repo, or a local path. Empty private repos can be seeded from this machine."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }
            Row {
              spacing: Style.space(8)
              Button {
                text: root.busy ? "Switching…" : "Save"
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
                onClicked: root.saveEditRepo()
              }
              Button {
                text: "Cancel"
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.busy
                onClicked: root.cancelEditRepo()
              }
            }
          }
        }
        TablePair { label: "Branch"; value: String((root.status.branch || "—") + (root.status.head ? " @ " + root.status.head : "")) }
        TablePair {
          label: "Source commit"
          value: {
            var when = root.status.remote_committed_at || root.status.head_committed_at
            var commit = root.status.remote_head || root.status.head || "—"
            return commit + " • " + Model.relativeAgo(when)
          }
        }
        TablePair { label: "Ahead / behind"; value: String(root.status.ahead || 0) + " / " + String(root.status.behind || 0) }
        TablePair { label: "Last apply"; value: Model.relativeAgo(root.status.last_apply_at) }
        TablePair { label: "Last plugin publish"; value: Model.relativeAgo(root.status.last_publish_at) }
        TablePair { label: "Plugin"; value: "Sync Mesh " + String((root.status && root.status.plugin_version) || "1.4.0") }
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
      }

      Text {
        visible: !!(root.status && root.status.fetch_error)
        width: parent.width
        textFormat: Text.PlainText
        text: "Fetch: " + root.status.fetch_error
        color: root.urgent
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        wrapMode: Text.WordWrap
      }

    }
  }

  Component {
    id: tabChangesComp
    Column {
      width: parent.width
      spacing: Style.space(10)

      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: "Everything in your config repo and on this machine, item by item. Tick what you want, then Apply ticked to this machine or Send ticked to the repo. Only ticked items change, and a backup is written before anything is applied."
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        wrapMode: Text.WordWrap
      }

      Flow {
        width: parent.width
        spacing: Style.space(6)
        Button {
          text: "Apply ticked to this machine (" + root.applySelection.count + ")"
          iconText: "󰁨"
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.caption
          bordered: true
          enabled: !root.busy && root.applySelection.count > 0
          onClicked: root.requestCatalogue("apply")
        }
        Button {
          text: "Send ticked to the repo (" + root.publishSelection.count + ")"
          iconText: "󰓂"
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.caption
          bordered: true
          enabled: !root.busy && root.publishSelection.count > 0
          onClicked: root.requestCatalogue("publish")
        }
        Button {
          text: "Untick all"
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.caption
          enabled: Model.pickedCount(root.catalogueEntries, root.catPicks) > 0
          onClicked: root.catPicks = ({})
        }
      }

      Toggle {
        width: parent.width
        label: "Show items that are already the same"
        description: "Off: only items that differ between this machine and the repo are listed."
        checked: root.showSame
        foreground: root.foreground
        accent: root.accent
        fontFamily: root.fontFamily
        titleSize: Style.font.bodySmall
        descriptionSize: Style.font.caption
        onClicked: root.showSame = !root.showSame
      }

      Column {
        visible: root.conflictFiles.length > 0
        width: parent.width
        spacing: Style.space(6)
        PanelSectionHeader { text: "GIT CONFLICTS — PICK A SIDE FOR EACH"; foreground: root.foreground; fontFamily: root.fontFamily }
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
                foreground: root.foreground
                fontFamily: root.fontFamily
                onClicked: root.resolveConflict(String(modelData), "ours")
              }
              Button {
                text: "Take incoming"
                fontSize: Style.font.caption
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
        textFormat: Text.PlainText
        text: root.busy ? "Reading the repo…" : "Nothing to list yet. Press r to refresh."
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        horizontalAlignment: Text.AlignHCenter
      }

      Repeater {
        model: root.catalogueCategories
        Column {
          id: catBlock
          required property var modelData
          readonly property var rows: Model.entriesForCategory(root.catalogueEntries, modelData.id, root.showSame)
          readonly property bool expanded: !!root.openCats[modelData.id]
          visible: rows.length > 0
          width: parent.width
          spacing: Style.space(4)

          Rectangle {
            width: parent.width
            implicitHeight: catHead.implicitHeight + Style.space(14)
            radius: Style.cornerRadius
            color: catHeadMa.containsMouse ? root.accentGlow : root.cardBg
            border.width: 1
            border.color: root.cardBorder

            Row {
              id: catHead
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.leftMargin: Style.space(10)
              anchors.rightMargin: Style.space(10)
              spacing: Style.space(8)

              Text {
                textFormat: Text.PlainText
                text: catBlock.expanded ? "▼" : "▶"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                anchors.verticalCenter: parent.verticalCenter
              }
              Column {
                width: parent.width - Style.space(20) - catTickBtn.width - parent.spacing * 2
                anchors.verticalCenter: parent.verticalCenter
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
                  text: {
                    var _ = root.catPicks
                    var m = catBlock.modelData
                    var picked = Model.pickedCount(catBlock.rows, root.catPicks)
                    return m.in_repo + " in the repo · " + m.to_apply + " can be applied · " + m.to_publish + " can be sent"
                      + (picked > 0 ? " · " + picked + " ticked" : "")
                  }
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
              }
              Button {
                id: catTickBtn
                text: "Tick all to apply"
                fontSize: Style.font.caption
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: catBlock.modelData.to_apply > 0
                anchors.verticalCenter: parent.verticalCenter
                onClicked: root.catPicks = Model.pickCategory(root.catalogueEntries, root.catPicks, catBlock.modelData.id, "apply", true)
              }
            }
            MouseArea {
              id: catHeadMa
              anchors.fill: parent
              anchors.rightMargin: catTickBtn.width + Style.space(12)
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.toggleCategory(catBlock.modelData.id)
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

      Column {
        visible: root.hiddenCount > 0
        width: parent.width
        spacing: Style.space(6)
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: root.hiddenCount + " item" + (root.hiddenCount === 1 ? " is" : "s are") + " on your ignore list and never synced automatically. You can still tick them here."
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }
        Button {
          text: "Unhide all (" + root.hiddenCount + ")"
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

  component CatalogueRow: Rectangle {
    id: rowRoot
    property var entry: ({})
    readonly property bool picked: !!root.catPicks[String(entry.id || "")]
    readonly property bool actionable: !!(entry.can_apply || entry.can_publish)
    readonly property string entryState: String(entry.state || "")
    implicitHeight: rowCol.implicitHeight + Style.space(14)
    radius: Style.cornerRadius
    color: picked ? root.accentSoft : (rowMa.containsMouse && actionable ? root.accentGlow : "transparent")
    border.width: 1
    border.color: picked ? root.accent : root.cardBorder
    opacity: actionable ? 1 : 0.6

    Row {
      id: rowCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      Rectangle {
        width: Style.space(18)
        height: Style.space(18)
        radius: Style.space(3)
        anchors.verticalCenter: parent.verticalCenter
        color: rowRoot.picked ? root.accent : "transparent"
        border.width: 1
        border.color: rowRoot.actionable ? root.accent : root.cardBorder
        Text {
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: rowRoot.picked ? "✓" : ""
          color: root.bar ? root.bar.background : Commons.Color.background
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }
      }

      Column {
        width: parent.width - Style.space(28) - stateChip.width - parent.spacing * 2
        spacing: 2
        anchors.verticalCenter: parent.verticalCenter
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: String(rowRoot.entry.name || rowRoot.entry.id || "")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
          wrapMode: Text.WordWrap
        }
        Text {
          visible: text !== ""
          width: parent.width
          textFormat: Text.PlainText
          text: String(rowRoot.entry.detail || "")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
          maximumLineCount: 2
          elide: Text.ElideRight
        }
        Text {
          visible: !!rowRoot.entry.runs_code && !!rowRoot.entry.can_apply
          width: parent.width
          textFormat: Text.PlainText
          text: "Runs code on this machine: apply it only if you trust it."
          color: root.urgent
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          wrapMode: Text.WordWrap
        }
      }

      Rectangle {
        id: stateChip
        anchors.verticalCenter: parent.verticalCenter
        width: chipText.implicitWidth + Style.space(12)
        height: chipText.implicitHeight + Style.space(6)
        radius: height / 2
        color: rowRoot.entryState === "conflict" ? Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.18)
          : (rowRoot.entryState === "same" ? root.cardBg : root.accentSoft)
        Text {
          id: chipText
          anchors.centerIn: parent
          textFormat: Text.PlainText
          text: Model.catalogueStateShort(rowRoot.entryState)
          color: rowRoot.entryState === "conflict" ? root.urgent : (rowRoot.entryState === "same" ? root.dim : root.accent)
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }

    MouseArea {
      id: rowMa
      anchors.fill: parent
      hoverEnabled: true
      enabled: rowRoot.actionable
      cursorShape: rowRoot.actionable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.toggleCatalogue(String(rowRoot.entry.id || ""))
    }
  }

  component GuideStep: Row {
    property string step: ""
    property string title: ""
    property string body: ""
    width: parent ? parent.width : 100
    spacing: Style.space(10)

    Rectangle {
      width: Style.space(22)
      height: Style.space(22)
      radius: width / 2
      color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.18)
      anchors.top: parent.top
      Text {
        textFormat: Text.PlainText
        anchors.centerIn: parent
        text: step
        color: root.accent
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }

    Column {
      width: parent.width - Style.space(32)
      spacing: Style.space(3)
      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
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
    }
  }

  component FileRow: Rectangle {
    id: fileRowRoot
    property string pathLabel: ""
    property string localPath: ""
    property string repoPath: ""
    property string summary: ""
    property string statusLabel: ""
    property Component extra: Item { width: 0; height: 1 }
    property bool clickable: true
    width: parent ? parent.width : 100
    implicitHeight: Math.max(fileCol.implicitHeight, extraLoader.implicitHeight) + Style.space(12)
    radius: Style.cornerRadius
    color: root.cardBg
    border.width: 1
    border.color: root.cardBorder

    Row {
      anchors.fill: parent
      anchors.leftMargin: Style.space(8)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(6)

      Column {
        id: fileCol
        width: parent.width - (extraLoader.item ? extraLoader.width + parent.spacing : 0) - (fileRowRoot.clickable ? actionButtons.width + parent.spacing : 0)
        anchors.verticalCenter: parent.verticalCenter
        spacing: 2
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: fileRowRoot.pathLabel
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
          font.bold: true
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
        spacing: Style.space(4)
        anchors.verticalCenter: parent.verticalCenter

        Rectangle {
          id: fmBtn
          width: Style.space(30)
          height: Style.space(28)
          radius: Style.cornerRadius > 0 ? Style.space(4) : 0
          color: fmMa.containsMouse ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.22) : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.06)
          border.width: 1
          border.color: fmMa.containsMouse ? root.accent : root.cardBorder

          Text {
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: "󰉋"
            color: fmMa.containsMouse ? root.accent : root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
          }

          MouseArea {
            id: fmMa
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.openFile(fileRowRoot.pathLabel, fileRowRoot.localPath, fileRowRoot.repoPath)
          }
        }

        Rectangle {
          id: termBtn
          width: Style.space(30)
          height: Style.space(28)
          radius: Style.cornerRadius > 0 ? Style.space(4) : 0
          color: termMa.containsMouse ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.22) : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.06)
          border.width: 1
          border.color: termMa.containsMouse ? root.accent : root.cardBorder

          Text {
            anchors.centerIn: parent
            textFormat: Text.PlainText
            text: "󰞷"
            color: termMa.containsMouse ? root.accent : root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
          }

          MouseArea {
            id: termMa
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.openTerminal(fileRowRoot.pathLabel, fileRowRoot.localPath, fileRowRoot.repoPath)
          }
        }
      }
    }
  }

  component QuickPill: Rectangle {
    property string icon: ""
    property string label: ""
    property string value: ""
    property color highlightColor: root.foreground
    implicitHeight: Style.space(42)
    radius: Style.cornerRadius
    color: root.cardBg
    border.width: 1
    border.color: root.cardBorder
    Column {
      anchors.centerIn: parent
      spacing: 1
      Row {
        anchors.horizontalCenter: parent.horizontalCenter
        spacing: Style.space(4)
        Text {
          textFormat: Text.PlainText
          text: icon
          color: highlightColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
        Text {
          textFormat: Text.PlainText
          text: value
          color: highlightColor
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: true
        }
      }
      Text {
        textFormat: Text.PlainText
        anchors.horizontalCenter: parent.horizontalCenter
        text: label
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption - 2
      }
    }
  }

  component CardBox: Rectangle {
    default property alias content: innerCol.children
    width: parent.width
    implicitHeight: innerCol.implicitHeight + Style.space(16)
    radius: Style.cornerRadius
    color: root.cardBg
    border.width: 1
    border.color: root.cardBorder

    Column {
      id: innerCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Style.space(8)
      spacing: Style.space(6)
    }
  }

  component TablePair: Item {
    property string label: ""
    property string value: ""
    width: parent.width
    implicitHeight: Math.max(pairLabel.implicitHeight, pairVal.implicitHeight)
    Text {
      id: pairLabel
      textFormat: Text.PlainText
      text: label
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.left: parent.left
      anchors.top: parent.top
      width: Math.min(Style.space(140), parent.width * 0.34)
      wrapMode: Text.WordWrap
    }
    Text {
      id: pairVal
      textFormat: Text.PlainText
      text: value
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      anchors.left: pairLabel.right
      anchors.leftMargin: Style.space(8)
      anchors.right: parent.right
      wrapMode: Text.WordWrap
    }
  }
}
