import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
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
  // The panel's own strings, in i18n/<language>.json, following the language
  // picked in Setup the way the built-in panels follow Commons.I18n.
  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  function tr(key) { return strings.t(key) }
  // A counted string: the plural form for n, with n written for the language.
  function trn(key, n) { return strings.tn(key, Number(n)).arg(Commons.I18n.formatNumber(Number(n))) }
  // Category names come from the helper in English; the catalog has them by id.
  function categoryTitle(id, english) {
    var key = "categoryTitle." + String(id || "")
    var t = strings.t(key)
    return t && t !== key ? t : String(english || "")
  }
  // Handed to Model.js so its labels translate too.
  readonly property var translator: ({
    t: function(key) { return strings.t(key) },
    n: function(key, count) { return strings.tn(key, Number(count)) }
  })
  readonly property string scriptPath: String(Qt.resolvedUrl("scripts/config_sync.py")).replace(/^file:\/\//, "")

  property bool busy: false
  // Storage and repo facts on the overview: folded unless opened, or unless
  // something there needs attention.
  property bool detailsOpen: false
  readonly property bool storageShown: detailsOpen
    || !!(status && status.storage && status.storage.near_limit)
  readonly property bool repoShown: detailsOpen || editingRepo
    || !!(status && status.fetch_error) || syncState === "invalid"
  readonly property bool detailsShown: storageShown || repoShown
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
  // Hero meta: a few words, the way the built-in heroes read (PanelHero
  // uppercases it).
  readonly property string heroStatus: {
    if (!configured) return busy ? tr("hero.connecting") : tr("hero.notLinked")
    if (busy) {
      var what = progressText || (pendingAction === "connect" ? tr("hero.downloading") : tr("hero.working"))
      return what + (busySeconds >= 3 ? " · " + tr("hero.seconds").arg(busySeconds) : "")
    }
    if (syncState === "error") return tr("hero.error")
    if (syncState === "invalid") return tr("hero.invalid")
    if (syncState === "conflicts") return tr("hero.conflicts")
    if (syncState === "empty") return tr("hero.empty")
    if (alarming) return tr("hero.both")
    if (syncState === "in-sync") return tr("hero.inSync")
    var parts = []
    if (catCounts.receive > 0) parts.push(trn("hero.toReceive", catCounts.receive))
    if (catCounts.send > 0) parts.push(trn("hero.toSend", catCounts.send))
    return parts.length ? parts.join(" · ") : tr("hero.inSync")
  }
  // After an apply or send the report below lists what moved, so the line
  // under the hero only adds what the report does not.
  function reportLine(r) {
    if (r && r.direction === "apply" && Number(r.files || 0) > 0) return tr("line.backupMade")
    return ""
  }
  // The panel offers Raise limit as a button, so the terminal hint that the
  // same message carries for CLI users is left out here.
  readonly property string errorShown: {
    var e = String(lastError || "")
    // Size limits get one short line; the Limits row and Raise limit carry the rest.
    if (lastFailure && lastFailure.limit === "max_clone_mib") return tr("line.cloneLimit")
    if (lastFailure && lastFailure.limit === "max_operation_mib") return tr("line.operationLimit")
    var cut = e.indexOf(" Press Raise limit")
    return (cut > 0 && lastFailure && lastFailure.suggested_mib) ? e.substring(0, cut) : e
  }
  // One short line under the hero. The CLI's status.sync_reason has the long
  // form with file names; the panel keeps to the gist.
  readonly property string summaryText: {
    if (busy) return tr("summary.busy")
    var st = status || {}
    if (syncState === "error") return tr("summary.error")
    if (syncState === "invalid") return tr("summary.invalid")
    if (syncState === "conflicts") return tr("summary.conflicts")
    if (syncState === "empty") return tr("summary.empty")
    if (firstSync) return tr("summary.firstSync")
    if (alarming) return tr("summary.both")
    // Not-picked counts live on the Choose categories, not here.
    var picked = ""
    if (syncState === "remote-ahead") {
      if (Number(st.behind || 0) > 0) return trn("summary.behind", st.behind)
      // The hero carries the count; this line says where it comes from.
      return tr("summary.updates") + picked
    }
    if (syncState === "local-ahead") {
      if (Number(st.ahead || 0) > 0) return trn("summary.ahead", st.ahead)
      var l = Number(st.local_changes || 0)
      return (l > 0 ? trn("summary.localChanges", l) : tr("summary.localChangesSome")) + picked
    }
    if (syncState === "ready") {
      var d = Number(st.unknown_differs || 0)
      return (d > 0 ? trn("summary.differs", d) : tr("summary.pickSide")) + picked
    }
    return (st.head ? tr("summary.matchesAt").arg(st.head) : tr("summary.matches")) + picked
  }
  // The one emphasised action on the overview.
  readonly property string primaryAction: {
    if (syncState === "empty" || syncState === "local-ahead") return "send"
    if (syncState === "remote-ahead" && !firstSync) return "receive"
    return "choose"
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
    { name: tr("tab.overview"), icon: "󰋼" },
    { name: tr("tab.choose"), icon: "󰄲" }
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

  // checkOnly: the background check learns what is new without updating
  // the clone, so it downloads no file contents (themes, videos).
  function refresh(fetch, checkOnly) {
    run(["snapshot"].concat(fetch ? ["--fetch"] : []).concat(checkOnly ? ["--check-only"] : []))
  }

  // One-click receiver flow: fetch the repo and install everything portable.
  // The helper deliberately stops for local edits or conflicts instead of
  // overwriting them, then this panel opens the review workspace.
  function refreshAndApply() {
    if (!configured) {
      lastError = tr("error.connectFirst")
      return
    }
    openOnChanges = false
    run(["sync"])
  }

  function connectRepo() {
    var url = String(repoUrlInput || "").trim()
    if (!url) {
      lastError = tr("error.pasteUrl")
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
      lastError = tr("error.pickBoth")
      activeTab = 1
      return
    }
    if (conflictFiles.length > 0) {
      lastError = tr("error.resolveBeforeApply")
      activeTab = 1
      return
    }
    if (selectedApplyFiles().length + selectedApplyShortcuts().length + selectedApplyPlugins().length + selectedBundleFiles("apply").length === 0 && !selectedApplyTheme()) {
      lastError = tr("error.checkIncoming")
      activeTab = 1
      return
    }
    confirmKind = "apply"
  }

  function requestPublish() {
    if (unresolvedBoth > 0) {
      lastError = tr("error.pickBoth")
      activeTab = 1
      return
    }
    if (conflictFiles.length > 0) {
      lastError = tr("error.resolveBeforePublish")
      activeTab = 1
      return
    }
    if (selectedPublishFiles().length + selectedPublishShortcuts().length + selectedPublishPlugins().length + selectedBundleFiles("publish").length === 0 && !selectedPublishTheme() && Number(status.ahead || 0) === 0) {
      lastError = tr("error.checkOutgoing")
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
      lastError = tr("error.resolveFirst")
      activeTab = 1
      return
    }
    if (sel.count === 0) {
      lastError = direction === "apply"
        ? tr("error.tickApply")
        : tr("error.tickSend")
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

  // ConfirmDialog shows one message at title size, so each stays short; the
  // details live in the result report after the action.
  // One short question, the way the built-in panels confirm; a warning, when
  // there is one, is a second short sentence.
  function confirmText() {
    var k = confirmKind
    var sel
    if (k === "apply-items" || k === "publish-items") {
      sel = k === "apply-items" ? applySelection : publishSelection
      var msg = trn(k === "apply-items" ? "confirm.applyItems" : "confirm.sendItems", sel.count)
      var warn = confirmWarning()
      return warn ? msg + " " + warn : msg
    }
    if (k === "receive-all") {
      // The first sync's "take everything" says what everything is.
      var pre = (status && status.receive_all) || null
      if (!pre || !Number(pre.items)) return tr("confirm.receiveAll")
      var take = trn("confirm.receiveAllCount", pre.items).arg(Model.formatBytes(pre.bytes))
      return Number(pre.replaces) > 0 ? take + " " + trn("confirm.replaces", pre.replaces) : take
    }
    if (k === "undo") return tr("confirm.undo")
    if (k === "publish") return syncState === "empty" ? tr("confirm.seed") : tr("confirm.sendTicked")
    if (k === "apply") {
      var w = confirmWarning()
      return tr("confirm.applyTicked") + (w ? " " + w : "")
    }
    if (k === "switch-repo") return tr("confirm.switchRepo")
    if (k === "resync-repo") return tr("confirm.resyncRepo")
    if (k === "resync-local") return tr("confirm.resyncLocal")
    if (k === "install-apps") return tr("confirm.installApps")
    return tr("confirm.unlink")
  }

  function confirmWarning() {
    var k = confirmKind
    if (k === "apply-items") {
      var c = applySelection.codeNames
      if (c.length === 1) return tr("confirm.runsCodeOne").arg(c[0])
      if (c.length > 1) return trn("confirm.runsCodeMany", c.length)
      return ""
    }
    if (k === "apply" || k === "publish") {
      var names = root.selectedRemovals(k)
      if (names.length === 0) return ""
      return trn(k === "apply" ? "confirm.deletesHere" : "confirm.deletesRepo", names.length)
    }
    return ""
  }

  function confirmButtonText() {
    switch (confirmKind) {
      case "disconnect": return tr("button.unlink")
      case "switch-repo": return tr("button.switch")
      case "resync-repo": return tr("button.match")
      case "resync-local": return tr("button.sendAll")
      case "install-apps": return tr("button.install")
      case "publish": return syncState === "empty" ? tr("button.seed") : tr("button.send")
      case "publish-items": return tr("button.send")
      case "apply-items": return tr("button.apply")
      case "receive-all": return tr("button.takeAll")
      case "undo": return tr("button.undo")
      default: return tr("button.apply")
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
      lastError = tr("error.pasteUrl")
      return
    }
    var current = String((status && status.repo_url) || "").replace(/\/+$/, "").replace(/\.git$/, "")
    var next = url.replace(/\/+$/, "").replace(/\.git$/, "")
    if (current && (next === current || next === current + ".git" || current === next + ".git")) {
      editingRepo = false
      lastMessage = tr("message.alreadyLinked")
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
      lastError = tr("error.noOutput")
      return
    }
    if (raw.length > 5 * 1024 * 1024) {
      lastError = tr("error.tooLarge")
      return
    }
    var data
    try {
      data = JSON.parse(raw)
    } catch (e) {
      lastError = tr("error.parse")
      return
    }
    progressText = ""
    if (data.report) lastReport = data.report
    if (!data.ok) {
      lastFailure = data
      lastError = String(data.error || tr("error.failed"))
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
    lastMessage = data.report ? reportLine(data.report) : String(data.message || "")
    if (data.connected)
      editingRepo = false
    if (data.status || data.configured === false || data.disconnected)
      applySnapshot(data)
    if (data.needs_review || data.needs_choice) {
      activeTab = 1
      lastMessage = String(data.message || tr("message.localEdits"))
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

  Component.onCompleted: refresh(true, true)

  Timer {
    interval: 10 * 60 * 1000
    running: true
    repeat: true
    onTriggered: if (!root.busy) root.refresh(true, true)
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
    text: "󰓦"
    tooltipText: configured ? root.tr("tooltip.barLinked") : root.tr("tooltip.barUnlinked")
    onPressed: function(b) {
      if (b === Qt.RightButton) root.refreshAndApply()
      else root.toggle()
    }
  }

  // Something to look at: the bar icon carries a small dot, as Tailscale's does.
  Rectangle {
    visible: root.pending && !root.opened
    width: 6
    height: 6
    radius: 3
    color: root.alarming ? root.urgent : root.foreground
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.rightMargin: 2
    anchors.topMargin: 4
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(420))
    // Capped like the built-in panels; longer content scrolls.
    contentHeight: panel.fittedContentHeight(mainCol.implicitHeight, Style.space(620))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: urlField.activeFocus || root.editingRepo

      onCloseRequested: {
        if (root.confirmKind !== "") root.confirmKind = ""
        else if (root.editingRepo) root.cancelEditRepo()
        else root.close()
      }
      onMoveRequested: function(dx, dy) {
        if (root.confirmKind !== "") {
          if (dx !== 0) confirm.selectedIndex = confirm.selectedIndex === 0 ? 1 : 0
          return
        }
        if (!root.configured) return
        if (dx !== 0) {
          var n = root.tabs.length
          root.activeTab = (root.activeTab + dx + n) % n
        } else if (dy !== 0) {
          contentScroll.contentY = Math.max(0, Math.min(contentScroll.contentHeight - contentScroll.height, contentScroll.contentY + dy * Style.space(48)))
        }
      }
      onActivateRequested: {
        if (root.confirmKind === "") return
        if (confirm.selectedIndex === 1) root.confirmCurrent()
        else root.confirmKind = ""
      }
      onTabRequested: function(direction) {
        if (root.confirmKind !== "") return
        if (!root.switchPanel(direction) && root.configured) root.activeTab = (root.activeTab + 1) % root.tabs.length
      }
      onTextKey: function(t) {
        if (root.confirmKind !== "") return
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
        // Shown whenever the content runs past the capped height, so a row cut
        // at the bottom edge reads as "scroll for more", not as a clipped panel.
        ScrollBar.vertical: ScrollBar { id: vScroll; visible: policy === ScrollBar.AlwaysOn; policy: contentScroll.contentHeight > contentScroll.height + 1 ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff }

        Column {
          id: mainCol
          // Leaves room for the scrollbar when the content scrolls.
          width: contentScroll.width - (vScroll.visible ? vScroll.width + Style.space(6) : 0)
          spacing: Style.space(12)

          PanelHero {
            id: hero
            width: parent.width
            title: "Sync Mesh"
            meta: root.heroStatus
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconOpacity: root.configured ? 1.0 : 0.5
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: "󰓦"
                color: root.alarming || root.syncState === "error" ? root.urgent : root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
            trailingControl: Component {
              PanelActionButton {
                visible: root.configured
                iconText: "󰑐"
                tooltipText: root.tr("tooltip.refresh")
                foreground: root.foreground
                fontFamily: root.fontFamily
                enabled: !root.busy
                onClicked: root.refresh(true)
              }
            }
          }

          // One status line, the way Dropbox shows its action status or error.
          Column {
            width: parent.width
            spacing: Style.space(8)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.lastError !== "" ? root.errorShown
                : (root.lastMessage !== "" ? root.lastMessage : (root.configured && root.activeTab === 0 ? root.summaryText : ""))
              visible: text !== ""
              color: root.lastError !== "" ? root.urgent : (root.lastMessage !== "" ? root.foreground : root.dim)
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
              maximumLineCount: 4
              elide: Text.ElideRight
            }

            Row {
              visible: root.lastError !== "" && !root.busy && (root.lastArgs.length > 0 || !!(root.lastFailure && root.lastFailure.suggested_mib))
              spacing: Style.spacing.sm

              Button {
                visible: !!(root.lastFailure && root.lastFailure.suggested_mib && root.lastFailure.limit)
                text: root.lastFailure && root.lastFailure.suggested_mib
                  ? root.tr("button.raiseLimit").arg(Model.formatBytes(Number(root.lastFailure.suggested_mib) * 1048576))
                  : ""
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                bordered: true
                onClicked: {
                  var f = root.lastFailure
                  var again = root.lastArgs
                  var againStdin = root.lastStdinData
                  root.raiseLimit(String(f.limit), Number(f.suggested_mib))
                  root.pendingArgs = again
                  root.pendingStdin = againStdin
                }
              }
              Button {
                visible: root.lastArgs.length > 0
                text: root.tr("button.retry")
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                onClicked: root.retryLast()
              }
            }
          }

          // ---------------- Not linked yet ----------------
          Column {
            visible: !root.configured
            width: parent.width
            spacing: Style.space(14)

            PanelSeparator { foreground: root.foreground }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: root.tr("setup.intro")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }

            GuideStep {
              step: "1"
              title: root.tr("setup.step1")
              body: root.tr("setup.step1Body")
              Row {
                spacing: Style.spacing.sm
                Button {
                  text: root.tr("button.openGithub")
                  iconText: "󰊤"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  bordered: true
                  onClicked: Quickshell.execDetached(["xdg-open", "https://github.com/new"])
                }
                Button {
                  text: root.tr("button.copyLogin")
                  tooltipText: root.tr("tooltip.copyLogin")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  onClicked: {
                    Quickshell.execDetached(["wl-copy", "gh auth login"])
                    root.lastMessage = root.tr("message.copiedLogin")
                  }
                }
              }
            }

            GuideStep {
              step: "2"
              title: root.tr("setup.step2")
              TextField {
                id: urlField
                width: parent.width
                placeholderText: "you/omarchy-config"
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
                spacing: Style.spacing.sm
                Button {
                  text: root.busy ? root.tr("button.connecting") : root.tr("button.connect")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  fontSize: Style.font.bodySmall
                  bordered: true
                  selected: String(root.repoUrlInput).trim() !== ""
                  enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
                  onClicked: root.connectRepo()
                }
                Button {
                  text: root.tr("button.useExisting")
                  tooltipText: root.tr("tooltip.useExisting")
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
              title: root.tr("setup.step3")
              body: root.tr("setup.step3Body")
            }
          }

          // ---------------- Linked ----------------
          ButtonGroup {
            visible: root.configured
            options: [{ value: "0", label: root.tr("tab.overview") }, { value: "1", label: root.tr("tab.choose") }]
            value: String(root.activeTab)
            foreground: root.foreground
            background: "transparent"
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            focusable: false
            onChanged: function(v) { root.activeTab = Number(v) }
          }

          Loader {
            id: loader
            visible: root.configured
            width: parent.width
            sourceComponent: root.activeTab === 1 ? tabChangesComp : tabOverviewComp
          }
        }
      }

      ConfirmDialog {
        id: confirm
        anchors.fill: parent
        opened: root.confirmKind !== ""
        message: root.confirmKind !== "" ? root.confirmText() : ""
        confirmText: root.confirmButtonText()
        cancelText: root.tr("button.cancel")
        foreground: root.foreground
        fontFamily: root.fontFamily
        z: 20
        onOpenedChanged: if (opened) selectedIndex = 1
        onCanceled: root.confirmKind = ""
        onConfirmed: root.confirmCurrent()
      }
    }
  }

  Component {
    id: tabOverviewComp
    Column {
      width: parent ? parent.width : 0
      spacing: Style.space(12)

      Column {
        width: parent.width
        spacing: Style.space(6)

        ActionRow {
          icon: "󰄲"
          title: root.tr("action.choose")
          caption: root.tr("action.chooseHint")
          primary: root.primaryAction === "choose"
          onActivated: root.reviewChanges()
        }
        ActionRow {
          icon: "󰇚"
          title: root.tr("action.receive")
          caption: root.firstSync ? root.tr("action.receiveHintFirst") : root.tr("action.receiveHint")
          primary: root.primaryAction === "receive"
          enabled: !root.busy && root.syncState !== "empty"
          onActivated: root.requestReceiveAll()
        }
        ActionRow {
          icon: "󰕒"
          title: root.tr("action.send")
          caption: root.tr("action.sendHint")
          primary: root.primaryAction === "send"
          enabled: !root.busy
          onActivated: root.confirmKind = "resync-local"
        }
      }

      Row {
        spacing: Style.spacing.sm
        leftPadding: Style.space(10) - Style.spacing.controlPaddingX
        Button {
          text: root.tr("button.setUpApps")
          iconText: "󰏖"
          tooltipText: root.tr("tooltip.setUpApps")
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          iconSize: Style.font.bodySmall
          enabled: !root.busy
          onClicked: root.confirmKind = "install-apps"
        }
        Button {
          visible: !!(root.status && root.status.undo_available)
          text: root.tr("button.undoLastApply")
          iconText: "󰕌"
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          iconSize: Style.font.bodySmall
          enabled: !root.busy
          onClicked: root.confirmKind = "undo"
        }
      }

      // Last send or apply: what moved, and what stayed behind and why.
      Column {
        visible: !!root.lastReport
        width: parent.width
        spacing: Style.space(10)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: {
            var r = root.lastReport
            if (!r) return ""
            if (Number(r.files || 0) === 0) return r.direction === "apply" ? root.tr("report.nothingToApply") : root.tr("report.nothingNew")
            return root.trn(r.direction === "apply" ? "report.applied" : "report.sent", r.files).arg(Model.formatBytes(r.bytes))
          }
        }
        Column {
          width: parent.width
          spacing: Style.space(6)
          Repeater {
            model: root.lastReport ? (root.lastReport.moved || []) : []
            InfoRow {
              required property var modelData
              width: parent.width
              icon: Model.categoryIcon(modelData.category)
              title: root.categoryTitle(modelData.category, modelData.title)
              detail: Model.itemsLine(modelData.items, 3, root.translator)
              trailing: Number(modelData.bytes || 0) > 0 ? Model.formatBytes(modelData.bytes) : ""
            }
          }
        }

        SectionHead {
          visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 0
          text: root.lastReport ? root.tr("report.leftOut").arg(root.lastReport.left_out_count) : ""
        }
        Column {
          visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 0
          width: parent.width
          spacing: Style.space(6)
          Repeater {
            model: root.lastReport ? (root.lastReport.left_out || []).slice(0, 6) : []
            InfoRow {
              required property var modelData
              width: parent.width
              icon: "󰜺"
              iconColor: root.dim
              // The file's name and why; the full path and reason are in the hover.
              title: String(modelData.path || "").replace(/\/+$/, "").split("/").pop()
              detail: String(modelData.reason || "").replace(/\s*\([^)]*\)\s*$/, "")
              hoverText: String(modelData.path || "") + "\n" + String(modelData.reason || "")
            }
          }
          Text {
            visible: !!root.lastReport && Number(root.lastReport.left_out_count || 0) > 6
            textFormat: Text.PlainText
            text: root.lastReport ? root.tr("report.more").arg(Number(root.lastReport.left_out_count) - 6) : ""
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }
      }

      // Storage and repo facts fold into one Details row, so the overview
      // ends on a whole row under the height cap; it opens by itself when
      // something there needs attention.
      Column {
        width: parent.width
        spacing: Style.space(10)
        PanelSeparator { foreground: root.foreground }
        CursorSurface {
          width: parent.width
          implicitHeight: detailsRow.implicitHeight + Style.spacing.rowPaddingX
          hasCursor: detailsMa.containsMouse
          foreground: root.foreground
          MouseArea {
            id: detailsMa
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.detailsOpen = !root.detailsOpen
          }
          RowLayout {
            id: detailsRow
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(10)
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(10)
            Text {
              textFormat: Text.PlainText
              text: "󰋽"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
              Layout.alignment: Qt.AlignVCenter
            }
            Text {
              Layout.fillWidth: true
              textFormat: Text.PlainText
              text: root.tr("section.details")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              elide: Text.ElideRight
            }
            Text {
              visible: !root.detailsShown
              Layout.maximumWidth: detailsRow.width * 0.5
              textFormat: Text.PlainText
              text: {
                var st = root.status || {}
                var bits = [Model.repoName(st.repo_url) || ""]
                if (st.storage) bits.push(Model.formatBytes(st.storage.worktree_bytes))
                return bits.filter(function(b) { return b !== "" }).join(" · ")
              }
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideMiddle
            }
            Text {
              textFormat: Text.PlainText
              text: root.detailsShown ? "󰅀" : (Commons.I18n.rightToLeft ? "󰅁" : "󰅂")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.icon
              Layout.alignment: Qt.AlignVCenter
            }
          }
        }
      }

      // Storage and limits.
      Column {
        visible: root.storageShown && !!(root.status && root.status.storage)
        width: parent.width
        spacing: Style.space(10)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: root.tr("section.storage")
          action: Component {
            PanelActionButton {
              visible: !!(root.status.storage && root.status.storage.near_limit)
              iconText: "󰁝"
              tooltipText: root.tr("tooltip.raiseClone")
              foreground: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              onClicked: {
                var lim = (root.status.storage && root.status.storage.limits) || {}
                root.raiseLimit("max_clone_mib", Number(lim.max_clone_mib || 8192) * 2)
              }
            }
          }
        }
        Column {
          width: parent.width
          spacing: Style.spacing.labelGap
          InfoPair { label: root.tr("pair.repoFiles"); value: Model.formatBytes((root.status.storage || {}).worktree_bytes) }
          InfoPair {
            label: root.tr("pair.history")
            value: {
              var s = root.status.storage || {}
              return s.partial_clone ? root.tr("value.slim").arg(Model.formatBytes(s.history_bytes)) : Model.formatBytes(s.history_bytes)
            }
          }
          InfoPair {
            label: root.tr("pair.limits")
            tone: (root.status.storage && root.status.storage.near_limit) ? root.urgent : root.foreground
            value: {
              var lim = (root.status.storage || {}).limits || {}
              return root.tr("value.limits").arg(Model.formatBytes(Number(lim.max_clone_mib || 0) * 1048576)).arg(Number(lim.max_file_mib || 0))
            }
          }
          InfoPair {
            visible: Number((root.status.storage || {}).cleaned_bytes || 0) > 0
            label: root.tr("pair.cleanedUp")
            value: Model.formatBytes((root.status.storage || {}).cleaned_bytes)
          }
        }
      }

      // The linked repo.
      Column {
        visible: root.repoShown
        width: parent.width
        spacing: Style.space(10)

        PanelSeparator { foreground: root.foreground }
        SectionHead {
          text: root.tr("section.repo")
          action: Component {
            PanelActionButton {
              visible: !root.editingRepo
              iconText: "󰏫"
              tooltipText: root.tr("tooltip.editRepo")
              foreground: root.foreground
              fontFamily: root.fontFamily
              enabled: !root.busy
              onClicked: root.startEditRepo()
            }
          }
        }

        Column {
          visible: root.editingRepo
          width: parent.width
          spacing: Style.space(8)
          onVisibleChanged: if (visible) repoEditField.forceActiveFocus()

          TextField {
            id: repoEditField
            width: parent.width
            placeholderText: "you/omarchy-config"
            text: root.repoUrlInput
            foreground: root.foreground
            font.family: root.fontFamily
            enabled: !root.busy
            onTextChanged: root.repoUrlInput = text
            onAccepted: root.saveEditRepo()
          }
          Row {
            spacing: Style.spacing.sm
            Button {
              text: root.busy ? root.tr("button.switching") : root.tr("button.save")
              bordered: true
              selected: true
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              enabled: !root.busy && String(root.repoUrlInput).trim() !== ""
              onClicked: root.saveEditRepo()
            }
            Button {
              text: root.tr("button.cancel")
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              enabled: !root.busy
              onClicked: root.cancelEditRepo()
            }
          }
        }

        Column {
          width: parent.width
          spacing: Style.spacing.labelGap
          InfoPair { visible: !root.editingRepo; label: root.tr("pair.remote"); value: Model.repoName(root.status.repo_url) || "—" }
          // Ahead / behind joins the branch only when it is not zero.
          InfoPair {
            label: root.tr("pair.branch")
            value: {
              var st = root.status || {}
              var v = String((st.branch || "—") + (st.head ? " @ " + st.head : ""))
              var a = Number(st.ahead || 0), b = Number(st.behind || 0)
              if (a > 0) v += " · " + root.tr("value.ahead").arg(a)
              if (b > 0) v += " · " + root.tr("value.behind").arg(b)
              return v
            }
          }
          InfoPair { label: root.tr("pair.lastApply"); value: Model.relativeAgo(root.status.last_apply_at, root.translator) }
          InfoPair { label: root.tr("pair.lastSend"); value: Model.relativeAgo(root.status.last_publish_at, root.translator) }
          InfoPair {
            label: root.tr("pair.profile")
            value: {
              var bits = []
              if (root.inspect && root.inspect.theme) bits.push(root.inspect.theme.display || root.inspect.theme.slug || "")
              if (root.inspect && root.inspect.bar && root.inspect.bar.position) bits.push(root.tr("value.bar").arg(root.inspect.bar.position))
              if (root.inspect && root.inspect.idle && root.inspect.idle.lock) bits.push(root.tr("value.lock").arg(Number(root.inspect.idle.lock) / 60))
              return bits.filter(function(b) { return b !== "" }).join(" · ") || "—"
            }
          }
          InfoPair { label: root.tr("pair.version"); value: String((root.status && root.status.plugin_version) || "1.4.0") }
          InfoPair {
            visible: !!(root.status && root.status.fetch_error)
            label: root.tr("pair.fetch")
            tone: root.urgent
            value: String(root.status.fetch_error || "")
          }
        }
      }
    }
  }

  Component {
    id: tabChangesComp
    Column {
      width: parent ? parent.width : 0
      spacing: Style.space(12)

      // One primary action (Apply), the others quieter.
      Item {
        width: parent.width
        implicitHeight: toolRow.implicitHeight

        Row {
          id: toolRow
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.spacing.sm

          Button {
            text: root.tr("button.applyCount").arg(root.applySelection.count)
            tooltipText: root.tr("tooltip.apply")
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            bordered: true
            selected: root.applySelection.count > 0
            enabled: !root.busy && root.applySelection.count > 0
            onClicked: root.requestCatalogue("apply")
          }
          Button {
            text: root.tr("button.sendCount").arg(root.publishSelection.count)
            tooltipText: root.tr("tooltip.send")
            foreground: root.foreground
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            enabled: !root.busy && root.publishSelection.count > 0
            onClicked: root.requestCatalogue("publish")
          }
          Button {
            visible: Model.pickedCount(root.catalogueEntries, root.catPicks) > 0
            text: root.tr("button.clear")
            tooltipText: root.tr("tooltip.clear")
            foreground: root.dim
            fontFamily: root.fontFamily
            fontSize: Style.font.bodySmall
            onClicked: root.catPicks = ({})
          }
        }

      }

      Column {
        visible: root.conflictFiles.length > 0
        width: parent.width
        spacing: Style.space(6)
        SectionHead { text: root.tr("section.conflicts"); tone: root.urgent }
        Repeater {
          model: root.conflictFiles
          ConflictRow {
            required property var modelData
            width: parent.width
            path: String(modelData)
          }
        }
      }

      Text {
        visible: root.catalogueEntries.length === 0
        width: parent.width
        topPadding: Style.space(8)
        bottomPadding: Style.space(8)
        textFormat: Text.PlainText
        text: root.busy ? root.tr("choose.reading") : root.tr("choose.empty")
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        horizontalAlignment: Text.AlignHCenter
      }

      Column {
        width: parent.width
        spacing: Style.space(4)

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
            spacing: Style.space(4)

            CursorSurface {
              width: parent.width
              implicitHeight: catHead.implicitHeight + Style.spacing.rowPaddingX
              hasCursor: catHeadMa.containsMouse
              foreground: root.foreground

              MouseArea {
                id: catHeadMa
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.toggleCategory(catBlock.modelData.id)
              }

              RowLayout {
                id: catHead
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Style.space(10)
                anchors.rightMargin: Style.space(8)
                spacing: Style.space(10)

                Text {
                  textFormat: Text.PlainText
                  text: Model.categoryIcon(catBlock.modelData.id)
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.heading
                  Layout.alignment: Qt.AlignVCenter
                }
                Text {
                  Layout.fillWidth: true
                  textFormat: Text.PlainText
                  text: root.categoryTitle(catBlock.modelData.id, catBlock.modelData.title)
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                }
                // The counts as small muted meta on the right, like Audio's percentages.
                Text {
                  Layout.maximumWidth: catHead.width * 0.45
                  textFormat: Text.PlainText
                  // Open, the rows show each state, so the meta is for closed categories.
                  text: catBlock.expanded ? "" : Model.categorySummary(catBlock.modelData, catBlock.picked, root.translator)
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
                PanelActionButton {
                  visible: catBlock.expanded && catBlock.modelData.to_apply > 0
                  iconText: "󰄹"
                  tooltipText: root.tr("tooltip.tickAll")
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  Layout.alignment: Qt.AlignVCenter
                  onClicked: {
                    root.catPicks = Model.pickCategory(root.catalogueEntries, root.catPicks, catBlock.modelData.id, "apply", true)
                    if (!catBlock.expanded) root.toggleCategory(catBlock.modelData.id)
                  }
                }
                Text {
                  textFormat: Text.PlainText
                  text: catBlock.expanded ? "󰅀" : (Commons.I18n.rightToLeft ? "󰅁" : "󰅂")
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.icon
                  Layout.alignment: Qt.AlignVCenter
                }
              }
            }

            Column {
              visible: catBlock.expanded
              width: parent.width
              spacing: Style.space(2)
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
          text: root.trn("choose.ignored", root.hiddenCount)
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
        Button {
          id: unhideBtn
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          text: root.tr("button.unhideAll")
          foreground: root.foreground
          fontFamily: root.fontFamily
          fontSize: Style.font.caption
          enabled: !root.busy
          onClicked: root.unhideAll()
        }
      }

      // The filter sits under the list, out of the way of the actions.
      Item {
        width: parent.width
        implicitHeight: sameSwitch.implicitHeight
        Text {
          anchors.left: parent.left
          anchors.leftMargin: Style.space(10)
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: root.tr("choose.showUnchanged")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }
        ToggleSwitch {
          id: sameSwitch
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          checked: root.showSame
          cursorRing: false
          foreground: root.foreground
          onToggled: root.showSame = !root.showSame
        }
      }
    }
  }

  // An action as a panel row, the way Dropbox offers its login: icon, title,
  // one line of caption. The primary one carries the selected fill.
  component ActionRow: CursorSurface {
    id: actionRow
    property string icon: ""
    property string title: ""
    property string caption: ""
    property bool primary: false
    signal activated()

    width: parent ? parent.width : 0
    implicitHeight: actionContent.implicitHeight + Style.spacing.rowPaddingX
    hasCursor: actionMa.containsMouse && enabled
    current: primary
    foreground: root.foreground
    opacity: enabled ? 1 : 0.5

    MouseArea {
      id: actionMa
      anchors.fill: parent
      hoverEnabled: true
      enabled: actionRow.enabled
      cursorShape: Qt.PointingHandCursor
      onClicked: actionRow.activated()
    }

    RowLayout {
      id: actionContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      Text {
        textFormat: Text.PlainText
        text: actionRow.icon
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.heading
        Layout.alignment: Qt.AlignVCenter
      }
      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        text: actionRow.title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        font.bold: actionRow.primary
        elide: Text.ElideRight
      }
    }

    // What the action does, on hover, as the built-in panels explain theirs.
    PanelToolTip {
      visible: actionMa.containsMouse && actionRow.caption !== ""
      text: actionRow.caption
    }
  }

  // One catalogue item: the kit's checkbox (as MultiSelect draws it), name,
  // what it holds, and its state as a badge.
  component CatalogueRow: CursorSurface {
    id: rowRoot
    property var entry: ({})
    readonly property bool picked: !!root.catPicks[String(entry.id || "")]
    readonly property bool actionable: !!(entry.can_apply || entry.can_publish)
    readonly property string entryState: String(entry.state || "")
    readonly property bool runsCode: !!entry.runs_code && !!entry.can_apply
    // Files, size, version and the rest live in the hover, so the list stays
    // one line per item.
    readonly property string hoverText: {
      var d = String(entry.detail || "")
      if (runsCode) d = (d ? d + "\n" : "") + root.tr("row.runsCode")
      return d
    }

    implicitHeight: rowContent.implicitHeight + Style.spacing.rowPaddingX
    hasCursor: rowMa.containsMouse && actionable
    current: picked
    foreground: root.foreground

    MouseArea {
      id: rowMa
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: rowRoot.actionable ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: if (rowRoot.actionable) root.toggleCatalogue(String(rowRoot.entry.id || ""))
    }

    PanelToolTip {
      visible: rowMa.containsMouse && rowRoot.hoverText !== ""
      text: rowRoot.hoverText
    }

    RowLayout {
      id: rowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)

      BorderSurface {
        id: checkbox
        Layout.preferredWidth: Style.space(16)
        Layout.preferredHeight: Style.space(16)
        Layout.alignment: Qt.AlignVCenter
        opacity: rowRoot.actionable ? 1 : 0.35
        radius: Math.max(2, Style.cornerRadius / 2)
        color: rowRoot.picked ? Style.selectedFillFor(root.foreground, Commons.Color.accent) : "transparent"
        borderSpec: rowRoot.picked
          ? Border.controlSpec("selected", root.foreground, Commons.Color.accent)
          : Border.controlSpec("normal", root.foreground, Commons.Color.accent)
        Text {
          anchors.centerIn: parent
          visible: rowRoot.picked
          textFormat: Text.PlainText
          text: "✓"
          color: Style.selectedStateColor(root.foreground, Commons.Color.accent)
          font.family: root.fontFamily
          font.pixelSize: Math.round(checkbox.height * 0.85)
          font.bold: true
        }
      }

      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        text: {
          var e = rowRoot.entry
          if (e.id === "active-theme" && e.theme_repo !== undefined)
            return e.theme_here ? root.tr("entry.activeThemeHere").arg(e.theme_repo).arg(e.theme_here)
                                : root.tr("entry.activeTheme").arg(e.theme_repo)
          return String(e.name || e.id || "")
        }
        color: root.foreground
        opacity: rowRoot.actionable ? 1 : 0.6
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
      }
      // Items that run code carry a quiet marker; the hover says so in words.
      Text {
        visible: rowRoot.runsCode
        textFormat: Text.PlainText
        text: "󰅩"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }

      StateBadge {
        Layout.alignment: Qt.AlignVCenter
        // A ticked "Not picked" item is no longer that: it reads Picked.
        text: rowRoot.picked && rowRoot.entryState === "not-picked" ? root.tr("state.picked") : Model.catalogueStateShort(rowRoot.entryState, root.translator)
        tone: Model.stateTone(rowRoot.entryState) === "urgent" ? root.urgent
          : (Model.stateTone(rowRoot.entryState) === "dim" && !rowRoot.picked ? root.dim : root.foreground)
      }
    }
  }

  // The shell's badge: PanelHero's detail pill (normal control border,
  // corner radius, bold small text), at caption size for rows.
  component StateBadge: BorderSurface {
    id: badge
    property string text: ""
    property color tone: root.dim
    visible: text !== ""
    implicitWidth: badgeText.implicitWidth + Style.space(10)
    implicitHeight: badgeText.implicitHeight + Style.space(4)
    color: "transparent"
    borderSpec: Border.controlSpec("normal", root.foreground, Commons.Color.accent)
    radius: Style.cornerRadius
    Text {
      id: badgeText
      anchors.centerIn: parent
      textFormat: Text.PlainText
      text: badge.text
      color: badge.tone
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
    }
  }

  // A merge conflict: the path, and the two ways out.
  component ConflictRow: CursorSurface {
    id: conflictRow
    property string path: ""
    implicitHeight: conflictContent.implicitHeight + Style.spacing.rowPaddingX
    hasCursor: conflictMa.containsMouse
    foreground: root.foreground
    MouseArea { id: conflictMa; anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.NoButton }
    RowLayout {
      id: conflictContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(8)
      spacing: Style.space(8)
      Text {
        Layout.fillWidth: true
        textFormat: Text.PlainText
        text: conflictRow.path
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideMiddle
      }
      Button {
        text: root.tr("button.keepMine")
        foreground: root.foreground
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        bordered: true
        onClicked: root.resolveConflict(conflictRow.path, "ours")
      }
      Button {
        text: root.tr("button.takeRepo")
        foreground: root.foreground
        fontFamily: root.fontFamily
        fontSize: Style.font.caption
        onClicked: root.resolveConflict(conflictRow.path, "theirs")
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
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.body
      font.bold: true
    }

    Column {
      id: stepCol
      anchors.left: stepNumber.right
      anchors.leftMargin: Style.space(6)
      anchors.right: parent.right
      spacing: Style.space(2)
      Text {
        width: parent.width
        textFormat: Text.PlainText
        text: title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        wrapMode: Text.WordWrap
      }
      Text {
        width: parent.width
        visible: body !== ""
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
        topPadding: children.length > 0 ? Style.space(8) : 0
      }
    }
  }

  // PanelSectionHeader with an optional trailing control; uppercase the way
  // the built-in panels print their section names.
  component SectionHead: Item {
    property string text: ""
    property color tone: Qt.darker(root.foreground, 1.4)
    property Component action: null
    width: parent ? parent.width : 100
    // A trailing control is a PanelActionButton; reserve its height up front
    // rather than reading it back, which would loop through the anchors.
    implicitHeight: action ? Math.max(headText.implicitHeight, Math.round(Math.max(Style.space(22), Style.font.icon + Style.spacing.sm * 2)) | 1) : headText.implicitHeight

    PanelSectionHeader {
      id: headText
      anchors.left: parent.left
      anchors.right: actionLoader.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      text: parent.text.toUpperCase()
      foreground: root.foreground
      fontFamily: root.fontFamily
      color: parent.tone
      elide: Text.ElideRight
    }
    Loader {
      id: actionLoader
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      sourceComponent: parent.action
    }
  }

  // A read-only report line: icon, title, caption, optional figure.
  // One line per report item: icon, name, the detail as muted meta, and a
  // size on the right. The whole text is in the hover.
  component InfoRow: Item {
    id: infoRow
    property string icon: ""
    property color iconColor: root.foreground
    property string title: ""
    property int titleElide: Text.ElideRight
    property string detail: ""
    property string trailing: ""
    property string hoverText: title + (detail ? "\n" + detail : "")
    implicitHeight: infoContent.implicitHeight

    MouseArea { id: infoMa; anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.NoButton }
    PanelToolTip {
      visible: infoMa.containsMouse && (infoTitle.truncated || infoDetail.truncated
        || infoRow.hoverText !== infoRow.title + (infoRow.detail ? "\n" + infoRow.detail : ""))
      text: infoRow.hoverText
    }

    RowLayout {
      id: infoContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(10)
      Text {
        textFormat: Text.PlainText
        text: infoRow.icon
        color: infoRow.iconColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }
      Text {
        id: infoTitle
        Layout.maximumWidth: infoContent.width * 0.5
        textFormat: Text.PlainText
        text: infoRow.title
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: infoRow.titleElide
        Layout.alignment: Qt.AlignVCenter
      }
      Text {
        id: infoDetail
        Layout.fillWidth: true
        textFormat: Text.PlainText
        text: infoRow.detail
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
        Layout.alignment: Qt.AlignVCenter
      }
      Text {
        visible: text !== ""
        textFormat: Text.PlainText
        text: infoRow.trailing
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        Layout.alignment: Qt.AlignVCenter
      }
    }
  }

  // Label and value on one line, as Dropbox and Power show their figures.
  component InfoPair: Item {
    property string label: ""
    property string value: ""
    property color tone: root.foreground
    width: parent ? parent.width : 100
    implicitHeight: Math.max(pairLabel.implicitHeight, pairValue.implicitHeight)
    Text {
      id: pairLabel
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: label
      color: root.foreground
      opacity: 0.6
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      id: pairValue
      anchors.left: pairLabel.right
      anchors.leftMargin: Style.space(12)
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      horizontalAlignment: Text.AlignRight
      textFormat: Text.PlainText
      text: value
      color: tone
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideMiddle
    }
  }
}
