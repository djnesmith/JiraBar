import Cocoa
import SwiftUI
import Foundation
import Defaults


/// Concrete payload for the per-issue user-field menu items — keeps the cast in the handler clean.
private final class IssueShortcutTarget {
    let issueKey: String
    let shortcut: UserFieldShortcut
    init(issueKey: String, shortcut: UserFieldShortcut) {
        self.issueKey = issueKey
        self.shortcut = shortcut
    }
}

/// Menu delegate that lazy-fetches the current value(s) of the user-picker fields exposed as
/// per-issue shortcuts and updates each shortcut item to render as
/// `<label>\n<user 1>\n<user 2>…`. Deferred until first hover so a menu refresh doesn't pay
/// for a per-shortcut REST call on every visible ticket up front.
private final class IssueSubmenuDelegate: NSObject, NSMenuDelegate {
    struct Target {
        let fieldId: String
        let label: String
        /// Color used for the assigned-user lines under this shortcut. When nil the delegate
        /// falls back to the ticket-status color passed in at construction time.
        let color: NSColor?
        weak var item: NSMenuItem?
    }
    let issueKey: String
    let targets: [Target]
    let fallbackColor: NSColor?
    private let jiraClient: JiraClient
    private var fetched = false

    init(issueKey: String, targets: [Target], fallbackColor: NSColor?, jiraClient: JiraClient) {
        self.issueKey = issueKey
        self.targets = targets
        self.fallbackColor = fallbackColor
        self.jiraClient = jiraClient
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Only fire once per menu lifetime — the fetched values are still fresh next time this
        // submenu is opened, and the enclosing menu triggers a full refreshMenu on any change
        // that would invalidate them.
        guard !fetched else { return }
        fetched = true
        for target in targets {
            jiraClient.getIssueFieldUsers(issueKey: issueKey, fieldId: target.fieldId) { [weak self] users in
                DispatchQueue.main.async {
                    guard let self, let item = target.item else { return }
                    item.attributedTitle = self.buildTitle(
                        label: target.label, users: users, color: target.color ?? self.fallbackColor
                    )
                }
            }
        }
    }

    /// Builds an attributed title: the resolved label (see `userFieldMenuLabel`) on the first line, one
    /// user per subsequent line in the
    /// resolved color (per-shortcut override, else the ticket status color; falls back to the
    /// secondary label color when neither is set). Users get a slightly smaller font so the
    /// label remains the anchor.
    private func buildTitle(label: String, users: [JiraUser]?, color: NSColor?) -> NSAttributedString {
        let attr = NSMutableAttributedString(
            string: AppDelegate.userFieldMenuLabel(configured: label, users: users)
        )
        guard let users, !users.isEmpty else { return attr }
        // Two-space indent per line so the user names visually nest under the label rather
        // than aligning flush with it — reads as a sublist.
        let names = users.map { "  " + $0.displayName }.joined(separator: "\n")
        let addition = NSMutableAttributedString(string: "\n" + names)
        let range = NSRange(location: 0, length: addition.length)
        addition.addAttribute(.foregroundColor, value: color ?? NSColor.secondaryLabelColor, range: range)
        addition.addAttribute(.font, value: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), range: range)
        attr.append(addition)
        return attr
    }
}

/// Defers work until a menu is first opened, then runs it once. Used by TODO, Recently Closed,
/// Recently Seen and Recently Approved PRs, whose per-ticket submenus each cost a transitions call
/// plus a dev-status call: paying that for a whole backlog on every refresh — for a section that
/// often goes unopened — would multiply the app's request volume for nothing.
private final class LazyMenuDelegate: NSObject, NSMenuDelegate {
    private let populate: () -> Void
    private var populated = false

    init(populate: @escaping () -> Void) {
        self.populate = populate
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !populated else { return }
        populated = true
        populate()
    }
}

/// A one-shot rendezvous between a fetch that starts early and the menu item it fills in.
///
/// Sections like TODO can start their network call at the top of a refresh, but their menu item
/// can only be inserted once the sections above it exist — so the data and the item become
/// available in either order. `deliver` and `onReady` are the two sides of that race and
/// resolve it whichever way it lands: data first is held until the item asks for it, item first
/// leaves a renderer waiting for the data.
///
/// Main-thread only. Every caller is already there (Alamofire's default response queue is
/// `.main`, and refreshMenu runs from a timer or a menu action), so this deliberately carries no
/// lock — one would only hide a threading mistake.
final class PendingSection<T> {
    private var value: T?
    private var render: ((T) -> Void)?
    private var delivered = false

    /// Hands over the fetched data. Later deliveries are ignored — a section renders once.
    func deliver(_ newValue: T) {
        guard !delivered else { return }
        delivered = true
        if let render {
            self.render = nil
            render(newValue)
        } else {
            value = newValue
        }
    }

    /// Registers the renderer for this section, running it immediately if the data already landed.
    func onReady(_ newRender: @escaping (T) -> Void) {
        if let value {
            self.value = nil
            newRender(value)
        } else {
            render = newRender
        }
    }
}

/// What the app knows about the TODO backlog at the moment the bulk-move dialog is opened.
///
/// `loading` is deliberately distinct from `loaded([])`. The TODO search runs concurrently with the
/// main one (see `startTodoFetch`), so a dialog opened in the ~0.3-0.5s after launch or a manual
/// Refresh can be built before that answer lands — and an empty To Do bucket reads as "the backlog
/// is empty", which is a different claim from "we have not heard back yet". This is the screen the
/// user decides what to move from, so the two must not look alike.
enum TodoBacklogState {
    /// No TODO JQL configured — there is no backlog, and nothing to say about one.
    case unconfigured
    /// A search is in flight and has never delivered. The dialog says so rather than showing zero rows.
    case loading
    /// The search came back as a failure and we have never had rows. Distinct from `loading` only in
    /// what the dialog says: "we could not reach Jira" and "we are still asking" lead to different
    /// user actions, and neither is "the backlog is empty".
    case failed
    /// The rows the most recent completed search delivered, in the order the menu renders them.
    case loaded([Issue])

    /// The rows to offer as bulk-move candidates — none until a search has actually answered.
    var issues: [Issue] {
        if case .loaded(let issues) = self { return issues }
        return []
    }

    /// Why the backlog rows may be missing from a bulk-move candidate list built right now, or nil
    /// when they are not. Only these two states have empty `issues` that must not read as
    /// "the backlog is empty".
    var gap: BulkBacklogGap? {
        switch self {
        case .loading:                return .searching
        case .failed:                 return .unreachable
        case .unconfigured, .loaded:  return nil
        }
    }
}

@main
class AppDelegate: NSObject, NSApplicationDelegate {

    @Default(.refreshRate) var refreshRate
    @Default(.jql) var jql
    @Default(.orgName) var orgName
    @Default(.instanceType) var instanceType
    @Default(.jiraHost) var jiraHost
    @Default(.transitionPrompts) var transitionPrompts
    @Default(.statusOrder) var statusOrder
    @Default(.statusDisplay) var statusDisplay
    @Default(.dashboardURL) var dashboardURL
    @Default(.userFieldShortcuts) var userFieldShortcuts
    @Default(.flagFieldId) var flagFieldId
    @Default(.allIssuesJQL) var allIssuesJQL
    @Default(.myDashboardURL) var myDashboardURL
    @Default(.githubSearchOrgs) var githubSearchOrgs
    @Default(.jiraGithubUserMapPath) var jiraGithubUserMapPath
    @Default(.jiraGithubUserMapBookmark) var jiraGithubUserMapBookmark
    @Default(.githubPRReviewerJiraFieldId) var githubPRReviewerJiraFieldId
    @Default(.showMyPRsSection) var showMyPRsSection
    @Default(.todoJQL) var todoJQL
    @Default(.todoMaxResults) var todoMaxResults
    @Default(.recentlyClosedJQL) var recentlyClosedJQL
    @Default(.recentlyClosedMaxResults) var recentlyClosedMaxResults
    @Default(.recentlySeenJQL) var recentlySeenJQL
    @Default(.recentlySeenMaxResults) var recentlySeenMaxResults
    @Default(.recentlyApprovedMaxResults) var recentlyApprovedMaxResults
    @Default(.showRecentlyApprovedSection) var showRecentlyApprovedSection

    @FromKeychain(.gitHubToken) var gitHubToken

    let jiraClient = JiraClient()

    /// Base web URL for opening pages in the browser — mirrors JiraClient.baseUrl.
    private var baseUrl: String {
        switch instanceType {
        case .cloud:  return "https://\(orgName).atlassian.net"
        case .server: return jiraHost.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
    }
    
    var statusBarItem: NSStatusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu: NSMenu = NSMenu()

    var timer: Timer? = nil

    /// Draws the Menu Background setting under every open menu — see `MenuBackdropInstaller`.
    private let menuBackdrop = MenuBackdropInstaller(solidity: { Defaults[.menuSolidity] })

    /// Refreshes again after one of JiraBar's own writes — see `refreshAfterWrite`. Built lazily
    /// because its `isBusy` closure reads `self`.
    private lazy var catchUpSchedule = CatchUpRefreshSchedule(
        isBusy: { [weak self] in self?.isRefreshing ?? false },
        action: { [weak self] in self?.refreshMenu() }
    )
    
    var preferencesWindow: NSWindow!
    var aboutWindow: NSWindow!
    var transitionWindow: NSWindow?
    var commentWindow: NSWindow?
    var userFieldWindow: NSWindow?
    var flagWindow: NSWindow?
    var uploadWindow: NSWindow?
    var bulkMoveWindow: NSWindow?
    /// What the bulk-move dialog shows next to each ticket key — see `BulkPRLineStore`.
    let bulkPRLines = BulkPRLineStore()

    /// Snapshot of the issues currently rendered in the menu. Captured at each refresh so the
    /// bulk-move dialog has a list of candidates without a fresh API call.
    private var lastIssues: [Issue] = []

    /// The TODO backlog rows the bulk-move dialog offers alongside `lastIssues`, and whether their
    /// search has answered yet — see `TodoBacklogState`.
    ///
    /// Held separately rather than merged into `lastIssues` on purpose. `lastIssues` is the *rendered
    /// main list*, and two other things read it as exactly that: `recentlySeenRows(alreadyShown:)`,
    /// whose whole job is "not already on screen above", and the menu-item gate below. Folding backlog
    /// keys into it would silently widen that exclusion set and drop Recently Seen rows that are not
    /// on screen at all. The merge belongs at the one call site that wants both — see
    /// `bulkMoveCandidates`.
    private var todoBacklog: TodoBacklogState = .unconfigured

    /// Flag state for every issue this refresh's searches reported on, keyed by issue key.
    ///
    /// **A missing key is unknown, not unflagged** — see `JiraClient.IssueExtras.flags`. Shared
    /// across all four searches rather than threaded through each section because it is also read
    /// by `attachIssueSubmenu`, which for TODO and the history sections runs on hover, long after
    /// the search that answered for that row has returned.
    ///
    /// Two searches can disagree about the same key — the TODO and Recently Seen queries overlap
    /// the main list, which is why `todoRows` and `recentlySeenRows` exist — but both answers
    /// describe the same ticket seconds apart, so last-write-wins within one refresh is fine.
    /// Across refreshes it is not: see `refreshGeneration`.
    private var issueFlags: [String: Bool] = [:]

    /// Which refresh `issueFlags` currently describes.
    ///
    /// `isRefreshing` cannot stand in for this. It is cleared by the *main* search's completion,
    /// while the three section searches are still in flight — so a refresh triggered right after
    /// the main list lands (which is exactly what `setFlag` does on success) races them. Without a
    /// generation check the losing refresh's answer overwrites the winner's, and a ticket whose
    /// flag was just cleared renders with no icon while its submenu still offers "Remove Flag".
    private var refreshGeneration = 0

    /// Strong references to the submenu delegates (per-issue field-value loaders and the TODO
    /// section's lazy builder). `NSMenu.delegate` is a weak reference, so without this they'd
    /// be released the moment refreshMenu finished and their deferred work would never fire.
    /// Cleared on each refresh.
    private var submenuDelegates: [any NSMenuDelegate] = []

    /// Guards against overlapping menu rebuilds (timer fire racing a manual Refresh) — two
    /// concurrent builds would interleave items on the same NSMenu.
    private var isRefreshing = false

    /// Set once by `checkForUpdates` when a newer release exists; `refreshMenu` re-appends the
    /// "New version available" item on every rebuild (removeAllItems would otherwise eat it).
    private var latestReleaseURL: URL?

    /// Debounces the external refresh notification (`com.dnesmith.jirabar.refresh`) — see
    /// `registerExternalRefreshObserver`, which creates it.
    private var externalRefreshDebouncer: RefreshDebouncer?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        migrateStatusOrderIfNeeded()
        NotificationCenter.default.addObserver(self, selector: #selector(AppDelegate.windowClosed), name: NSWindow.willCloseNotification, object: nil)
        guard let statusButton = statusBarItem.button else { return }
        let icon = NSImage(named: "mark-gradient-white-jira")
        // 16pt matches Apple's menu-bar-extras guidance and keeps the icon+count pair narrow.
        icon?.size = NSSize(width: 16, height: 16)
        icon?.isTemplate = true
        statusButton.image = icon
        statusButton.imagePosition = NSControl.ImagePosition.imageLeft
        // Snug the image and title together — the default 5pt gap between imageLeft and title
        // eats visible menu-bar real estate for no visual benefit.
        statusButton.imageHugsTitle = true
        
        statusBarItem.menu = menu
        menuBackdrop.start()

        scheduleRefreshTimer()
        registerExternalRefreshObserver()

        NSApp.setActivationPolicy(.accessory)

        checkForUpdates()
    }

    /// (Re)creates the refresh timer. Constructed unscheduled and added to the run loop exactly
    /// once, in `.common` mode, so refreshes keep firing while a menu is held open — the old
    /// scheduledTimer + add(.common) pair registered the timer twice at launch and the
    /// post-Preferences reschedule dropped `.common` entirely.
    private func scheduleRefreshTimer() {
        timer?.invalidate()
        let t = Timer(
            timeInterval: Double(refreshRate * 60),
            target: self,
            selector: #selector(refreshMenu),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(t, forMode: .common)
        timer = t
        t.fire()
    }

    /// The refresh to run after a write to Jira: now, and again on a schedule.
    /// `CatchUpRefreshSchedule` carries why one refresh is not enough.
    ///
    /// Only for writes that change what the search returns or renders — transitions, the user-field
    /// write (the user's JQL can match those fields directly) and the flag writes (the row marker
    /// comes from the search's own field value). Comments and attachments are excluded not because
    /// they change nothing — they bump `updated`, which reorders the Recently Seen section — but
    /// because a reorder inside a history submenu is not the vanishing row this exists to fix, and
    /// is not worth the extra rebuilds.
    ///
    /// Also used by the external notify path, whose whole purpose is to announce a write made
    /// outside the app — see `registerExternalRefreshObserver`, including why that one caller
    /// cannot gate on success. The poll timer keeps the plain `refreshMenu`: it has no write to
    /// catch up with.
    ///
    /// A manual Refresh neither starts nor cancels a schedule, while an external notification —
    /// also not a write in itself — gets the full one. The difference is what each *means*: the
    /// Refresh item means "rebuild now", so a schedule would be extra rebuilds nobody asked for,
    /// and cancelling one would strip the catch-up at the moment the user is hand-refreshing
    /// *because* the menu looks wrong. The notification means "something moved a ticket" (README's
    /// "automation that moves tickets over REST"), so a write is exactly what it is reporting.
    ///
    /// Known trade-off, deliberately accepted: `refreshMenu` empties the menu and only repopulates
    /// when the searches return, so a tick landing while the menu is held open blanks it briefly and
    /// loses hover position, and `submenuDelegates.removeAll()` drops any hover-triggered
    /// field-value load in flight (its completion is `[weak self]`), leaving those rows on their
    /// placeholder label. The poll timer has always been able to do this — it is registered in
    /// `.common` mode precisely so it fires while a menu is open — but these ticks make it
    /// systematic rather than a rare accident. Deferring a tick while the menu is open would be the
    /// wrong fix: the whole point is the user reopening the menu seconds after a move to check it
    /// landed. The right fix is a non-destructive rebuild, which is its own change.
    private func refreshAfterWrite() {
        refreshMenu()
        catchUpSchedule.restart()
    }

    /// Instant refresh from outside the app: `notifyutil -p com.dnesmith.jirabar.refresh` (from
    /// any shell or script that just moved a ticket) refreshes the menu without waiting for the
    /// poll timer. Darwin notify rather than NSDistributedNotificationCenter because notifyutil
    /// can post it with no payload and the sandbox permits observing it.
    ///
    /// Goes through `refreshAfterWrite`, not the plain rebuild: a notification exists to say a
    /// ticket just moved, so this path faces the same lagging search index as the app's own writes.
    /// It was previously covered only by accident — the debouncer's 1s fuse happened to put the
    /// search past most of the index window.
    ///
    /// **Fires the schedule unconditionally, unlike every in-app caller, which gate on the write
    /// having succeeded.** That asymmetry is the mechanism, not an oversight: a Darwin notification
    /// carries no payload — which is exactly why it is one — so there is nothing here to tell us
    /// whether the write it refers to landed, or whether it referred to a write at all. Faking a
    /// success check would mean inventing an answer.
    private func registerExternalRefreshObserver() {
        externalRefreshDebouncer = RefreshDebouncer { [weak self] in
            guard let self = self else { return }
            if self.isRefreshing {
                // The in-flight refresh's searches started before the notification and can
                // predate the ticket move — re-arm instead of letting refreshMenu's guard
                // silently drop the request.
                self.externalRefreshDebouncer?.poke()
            } else {
                // A burst from a shell loop is coalesced twice over: the debouncer collapses the
                // pokes into one fire, and `refreshAfterWrite` restarts the catch-up schedule
                // rather than laying a second set of timers over the first. Ten notifications in a
                // loop therefore leave one schedule, not ten.
                self.refreshAfterWrite()
            }
        }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(observer).takeUnretainedValue()
                NSLog("External refresh notification received")
                // Hop to main explicitly — poke() is main-queue-only, and relying on Darwin
                // notify delivering on the registering thread's run loop is too quiet a contract.
                DispatchQueue.main.async { delegate.externalRefreshDebouncer?.poke() }
            },
            "com.dnesmith.jirabar.refresh" as CFString,
            nil,
            .deliverImmediately
        )
    }

    /// Moves any entries the user had under the legacy `statusOrder` [String] key into the
    /// richer `statusDisplay` array (one-time, when the new key is still empty).
    private func migrateStatusOrderIfNeeded() {
        if statusDisplay.isEmpty && !statusOrder.isEmpty {
            statusDisplay = statusOrder.map { StatusDisplay(name: $0) }
            statusOrder = []
        }
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        // Insert code here to tear down your application
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

}

extension AppDelegate {
    @objc
    func refreshMenu() {
        guard !isRefreshing else { return }
        isRefreshing = true
        NSLog("Refreshing menu")
        self.menu.removeAllItems()
        self.submenuDelegates.removeAll()
        self.issueFlags.removeAll()
        self.refreshGeneration += 1
        let generation = self.refreshGeneration

        // PRs Without Tickets section: the GitHub search runs in parallel with the Jira fetch, and the
        // per-issue PR collection below feeds the exclusion set (a PR already rendered under
        // a ticket must not repeat here). All of it joins on myPRsGroup.
        let myPRsEnabled = self.showMyPRsSection
            && !self.gitHubToken.trimmingCharacters(in: .whitespaces).isEmpty
        // Runs concurrently with the main search below — see startTodoFetch.
        let todoPending = self.startTodoFetch()
        self.todoBacklog = AppDelegate.todoBacklogAtRefresh(
            searchStarted: todoPending != nil, current: self.todoBacklog
        )
        let recentlyClosedPending = self.startRecentlyClosedFetch()
        let recentlySeenPending = self.startRecentlySeenFetch()
        let myPRsGroup = DispatchGroup()
        let collectedURLsQueue = DispatchQueue(label: "myPRs.collectedURLs")
        var collectedPRURLs = Set<String>()
        var myPRsResults: [JiraPullRequest] = []

        if myPRsEnabled {
            let orgs = self.githubSearchOrgs
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            myPRsGroup.enter()
            GithubClient().searchMyPRs(orgs: orgs, token: self.gitHubToken.trimmingCharacters(in: .whitespaces)) { prs in
                myPRsResults = prs
                myPRsGroup.leave()
            }
        }

        jiraClient.getIssuesByJql() { resp, extras in
            self.isRefreshing = false
            self.recordFlags(extras.flags, generation: generation)
            let countTitle = AppDelegate.statusBarCountTitle(
                issueCount: resp.issues?.count, fetchFailed: extras.fetchFailed
            )
            self.statusBarItem.button?.title = countTitle
            NSLog("Refresh finished, menubar shows %@", countTitle)
            let ranks = extras.ranks
            if let issues = resp.issues {
                self.lastIssues = issues
                // A fresh list means a fresh set of PR lines: the rows below re-fetch theirs as they
                // build, and anything else (backlog rows, a rate-limited answer that read as "no PRs")
                // is re-asked at the next dialog open instead of standing until restart. Not while a
                // dialog is up — it captured its candidates at open and its rows would go blank.
                if self.bulkMoveWindow == nil { self.bulkPRLines.reset() }
                let display = self.statusDisplay
                let positionFor: (String) -> Int = { name in
                    display.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) ?? Int.max
                }
                let colorFor: (String) -> NSColor? = { name in
                    display.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.nsColor
                }
                let issuesByStatus = Dictionary(grouping: issues) { $0.fields.status.name }
                    .sorted { lhs, rhs in
                        let a = positionFor(lhs.key)
                        let b = positionFor(rhs.key)
                        if a != b { return a < b }
                        return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
                    }

                for (status, issuess) in issuesByStatus {
                    let group = AppDelegate.statusGroup(
                        status: status, issues: issuess, ranks: ranks,
                        color: colorFor(status), baseUrl: self.baseUrl
                    )

                    self.menu.addItem(.separator())
                    self.menu.addItem(group.header)

                    for issue in group.issues {
                        let issueItem = self.makeIssueRow(for: issue)

                        // Balanced by the leave in onPRsCollected — every client completion
                        // fires on success and failure alike.
                        if myPRsEnabled { myPRsGroup.enter() }
                        self.attachIssueSubmenu(to: issueItem, issue: issue, onPRsCollected: myPRsEnabled ? { merged in
                            collectedURLsQueue.async {
                                collectedPRURLs.formUnion(merged.map(\.url))
                                myPRsGroup.leave()
                            }
                        } : nil)

                        self.menu.addItem(issueItem)
                    }
                }
            }
            if let todoPending { self.appendTodoSection(todoPending) }
            if let recentlyClosedPending { self.appendRecentlyClosedSection(recentlyClosedPending) }
            if let recentlySeenPending { self.appendRecentlySeenSection(recentlySeenPending) }
            self.appendRecentlyApprovedSection()

            // PRs Without Tickets sits between the status groups and the utility items. Its submenu is
            // attached (or the whole section removed) once the searches and the per-issue PR
            // collection both finish; the item doubles as the staleness marker — if a newer
            // refresh rebuilt the menu, it's gone and the late results are dropped. It has no
            // action of its own: until the real submenu lands it shows the "Waiting on data…" row
            // makeSectionHeader gives it, which is also what keeps it from greying out for good.
            // This is the longest of the async sections to fill in — it joins on the per-issue PR
            // collection as well as the search — so it's the one that row exists for.
            if myPRsEnabled {
                let separator = NSMenuItem.separator()
                let myPRsItem = AppDelegate.makeSectionHeader(
                    title: "PRs Without Tickets",
                    symbolName: "arrow.triangle.pull"
                )
                self.menu.addItem(separator)
                self.menu.addItem(myPRsItem)
                myPRsGroup.notify(queue: .main) {
                    self.populateMyPRsSubmenu(
                        results: myPRsResults,
                        excludedURLs: collectedPRURLs,
                        item: myPRsItem,
                        separator: separator
                    )
                }
            }

            self.menu.addItem(.separator())
            let refreshItem = NSMenuItem(title: "Refresh", action: #selector(self.refreshMenu), keyEquivalent: "")
            refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            self.menu.addItem(refreshItem)
            
            let openSearchResultsItem = NSMenuItem(title: "Open Search results", action: #selector(self.openSearchResults), keyEquivalent: "")
            openSearchResultsItem.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
            self.menu.addItem(openSearchResultsItem)

            if !self.allIssuesJQL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let openAllItem = NSMenuItem(title: "Open All Issues", action: #selector(self.openAllIssues), keyEquivalent: "")
                openAllItem.image = NSImage(systemSymbolName: "tray.full", accessibilityDescription: nil)
                self.menu.addItem(openAllItem)
            }

            if let url = self.resolveExternalURL(self.dashboardURL) {
                let openDashboardItem = NSMenuItem(title: "Open Dashboard", action: #selector(self.openDashboard), keyEquivalent: "")
                openDashboardItem.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
                openDashboardItem.representedObject = url
                self.menu.addItem(openDashboardItem)
            }

            if let url = self.resolveExternalURL(self.myDashboardURL) {
                let openMyDashboardItem = NSMenuItem(title: "Open My Dashboard", action: #selector(self.openDashboard), keyEquivalent: "")
                openMyDashboardItem.image = NSImage(systemSymbolName: "person.crop.rectangle.stack", accessibilityDescription: nil)
                openMyDashboardItem.representedObject = url
                self.menu.addItem(openMyDashboardItem)
            }
            
            let createNewItem = NSMenuItem(title: "Create issue", action: #selector(self.openCreateNewIssue), keyEquivalent: "")
            createNewItem.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
            self.menu.addItem(createNewItem)

            if AppDelegate.shouldOfferBulkMove(main: self.lastIssues, backlog: self.todoBacklog) {
                let moveManyItem = NSMenuItem(title: "Move Multiple Issues…", action: #selector(self.openBulkMove), keyEquivalent: "")
                moveManyItem.image = NSImage(systemSymbolName: "arrow.left.arrow.right.square", accessibilityDescription: nil)
                self.menu.addItem(moveManyItem)
            }

            self.menu.addItem(.separator())
            self.menu.addItem(withTitle: "Preferences...", action: #selector(self.openPrefecencesWindow), keyEquivalent: "")
            self.menu.addItem(withTitle: "About JiraBar", action: #selector(self.openAboutWindow), keyEquivalent: "")
            self.menu.addItem(withTitle: "Quit", action: #selector(self.quit), keyEquivalent: "")
            self.appendUpdateItemIfNeeded()
        }
    }
    
    
    /// Starts the TODO backlog search, returning the handle `appendTodoSection` renders from —
    /// nil when neither a board Dashboard URL nor a TODO JQL is configured, which is how the
    /// caller knows to skip the section.
    ///
    /// Fired at the top of a refresh, alongside the main JQL search and the GitHub PR search,
    /// rather than from inside the main search's completion. The TODO rows don't depend on the
    /// main result in any way, so waiting for it only widened the window where the section has
    /// nothing to show — by the full cost of the primary search (~0.3–0.5s against the author's
    /// instance, visible in the unified log as one Jira request wave strictly following another).
    ///
    /// The identity lookup the assigned-to-me filter needs runs alongside the search for the same
    /// reason, and is fetched per refresh rather than cached: it is one small GET that the search
    /// it races is already paying for, and a cache would outlive a credentials change made in
    /// Preferences and go on filtering against the previous account.
    ///
    /// The filter is applied to the decoded rows rather than spliced into the query as `AND
    /// assignee != currentUser()`, which would be cheaper on the wire and need no `/myself` at all.
    /// The query is the user's text and ours to run, not to rewrite: it may already end in an
    /// `ORDER BY` that naive appending would land inside, and a JQL edit that silently changes what
    /// their own query means is worse than a request. Excluding after the fact is also what the
    /// menu's other overlap filter does — see `recentlySeenRows`.
    private func startTodoFetch() -> PendingSection<[Issue]>? {
        let board = BoardTodoQuery.boardRef(fromDashboardURL: dashboardURL)
        let fallbackQuery = AppDelegate.configuredQuery(todoJQL)
        guard board != nil || fallbackQuery != nil else { return nil }

        let generation = refreshGeneration
        let wanted = AppDelegate.maxResultsSetting(todoMaxResults)
        let pending = PendingSection<[Issue]>()
        let group = DispatchGroup()
        // Safe to write from both completions and read from the notify: Alamofire's default
        // response queue is main, which is also where the notify runs.
        var fetched: [Issue] = []
        var ranks: [String: String] = [:]
        var me: JiraUser?
        var searchFailed = false

        group.enter()
        resolveTodoQuery(board: board, fallback: fallbackQuery) { query in
            guard let query else {
                searchFailed = true
                group.leave()
                return
            }
            self.jiraClient.getIssuesByJql(
                jql: query,
                maxResults: AppDelegate.todoFetchSize(wanted) ?? self.todoMaxResults
            ) { resp, extras in
                fetched = resp.issues ?? []
                ranks = extras.ranks
                searchFailed = extras.fetchFailed
                self.recordFlags(extras.flags, generation: generation)
                group.leave()
            }
        }

        group.enter()
        jiraClient.getCurrentUser { user in
            me = user
            group.leave()
        }

        group.notify(queue: .main) {
            // Trim to the cap before the rank sort, not after. The search over-fetches, and rank
            // sorting the whole over-fetch would let the cap select by rank instead of by the
            // user's own ORDER BY — a different set of tickets on any query not already ordered by
            // rank, which is not a change this section's filter has any business making.
            let rows = AppDelegate.orderedByRank(
                AppDelegate.todoRows(fetched, excluding: me, limit: wanted), ranks: ranks
            )
            // Generation-guarded for the reason `recordFlags` is: a superseded refresh's answer
            // describes these tickets from before whatever the user just did to them, and this list
            // is what a bulk move would be aimed at.
            //
            // A failed search must not be recorded as `.loaded([])`. That is the conflation
            // `TodoBacklogState` exists to prevent, and it is worse here than in the menu: an empty
            // To Do bucket reads as "the backlog is empty", and it also empties `backlogOnlyKeys`,
            // which silently returns that status to auto-checking every row. The menubar `✕` only
            // answers for the main search, so a TODO-only failure has no other signal.
            if generation == self.refreshGeneration {
                self.todoBacklog = AppDelegate.todoBacklogAfterFetch(
                    rows: rows, searchFailed: searchFailed, current: self.todoBacklog
                )
            }
            // Deliberately not generation-guarded, unlike the line above: `PendingSection` is
            // one-shot per refresh and `appendTodoSection` re-checks that its menu item still
            // belongs to the live menu, so the section already drops a superseded answer by a
            // different route. The two are not inconsistent; they are guarded in different places.
            pending.deliver(rows)
        }
        return pending
    }

    /// Adds the "Recently Approved PRs" section: the PRs whose latest review from this user is an approval,
    /// newest-updated first.
    ///
    /// Built entirely on first open. It costs a search plus one enrichment per candidate, and this is a
    /// history rollup that may never be opened — the same trade the other two sections make.
    private func appendRecentlyApprovedSection() {
        guard showRecentlyApprovedSection else { return }
        let orgs = githubSearchOrgs
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let token = gitHubToken.trimmingCharacters(in: .whitespaces)
        guard !orgs.isEmpty, !token.isEmpty else { return }

        let separator = NSMenuItem.separator()
        let header = AppDelegate.makeSectionHeader(title: "Recently Approved PRs", symbolName: "hand.thumbsup")
        menu.addItem(separator)
        menu.addItem(header)

        // Floored at zero because `prefix` traps on a negative, and this is a free-text field.
        let wanted = max(AppDelegate.maxResultsSetting(recentlyApprovedMaxResults) ?? 10, 0)
        let delegate = LazyMenuDelegate { [weak self] in
            guard let self else { return }
            // Over-fetched because the approval filter runs after the search: `reviewed-by` includes PRs
            // whose latest review is a comment or a change request, so asking for exactly `wanted` would
            // land short.
            let client = GithubClient()
            client.searchReviewedByMe(orgs: orgs, token: token, limit: AppDelegate.overFetchCount(wanted)) { prs in
                guard !prs.isEmpty else { return }
                self.fetchGithubStatuses(for: prs) { statusByURL in
                    let approved = Array(
                        GithubClient.approvedByViewer(prs, statusByURL: statusByURL).prefix(wanted)
                    )
                    DispatchQueue.main.async {
                        guard let submenu = header.submenu else { return }
                        submenu.removeAllItems()
                        guard !approved.isEmpty else {
                            submenu.addItem(NSMenuItem(title: "No approvals found", action: nil, keyEquivalent: ""))
                            return
                        }
                        for pr in approved {
                            self.addPRMenuItem(pr: pr, ghStatus: statusByURL[pr.url], to: submenu, showOwnership: true)
                        }
                    }
                }
            }
        }
        header.submenu?.delegate = delegate
        submenuDelegates.append(delegate)
    }

    /// Starts the Recently Closed search, or nil when no query is configured.
    ///
    /// Deliberately keeps the order Jira returned rather than re-sorting by rank: this section is
    /// chronological, and the ordering belongs in the user's `ORDER BY` where they can change it.
    private func startRecentlyClosedFetch() -> PendingSection<[Issue]>? {
        guard let query = AppDelegate.configuredQuery(recentlyClosedJQL) else { return nil }

        let generation = refreshGeneration
        let pending = PendingSection<[Issue]>()
        jiraClient.getIssuesByJql(jql: query, maxResults: recentlyClosedMaxResults) { resp, extras in
            self.recordFlags(extras.flags, generation: generation)
            pending.deliver(resp.issues ?? [])
        }
        return pending
    }

    /// Starts the Recently Seen search, or nil when no query is configured. Ordering is the user's
    /// `ORDER BY`, same as Recently Closed.
    private func startRecentlySeenFetch() -> PendingSection<[Issue]>? {
        guard let query = AppDelegate.configuredQuery(recentlySeenJQL) else { return nil }

        let generation = refreshGeneration
        let pending = PendingSection<[Issue]>()
        jiraClient.getIssuesByJql(jql: query, maxResults: recentlySeenMaxResults) { resp, extras in
            self.recordFlags(extras.flags, generation: generation)
            pending.deliver(resp.issues ?? [])
        }
        return pending
    }

    /// Records what one search learned about flag state, unless a newer refresh has since started.
    ///
    /// The drop is the point — see `refreshGeneration`. A late answer from a superseded refresh is
    /// about the same tickets but from before whatever the user just did to them.
    private func recordFlags(_ flags: [String: Bool], generation: Int) {
        guard generation == refreshGeneration else { return }
        issueFlags.merge(flags) { _, new in new }
    }

    /// Recently Seen rows that are not already on screen in the main list.
    ///
    /// The default query cannot collide — it asks for tickets assigned to someone else, and the main
    /// query is normally scoped to you — but the main JQL is yours to write, and a project-wide one puts
    /// the same ticket in both places. Recently Closed needs no such filter: it is `statusCategory =
    /// Done` and this is `!= Done`, so the two are disjoint by construction.
    static func recentlySeenRows(_ seen: [Issue], alreadyShown: [Issue]) -> [Issue] {
        let shown = Set(alreadyShown.map(\.key))
        return seen.filter { !shown.contains($0.key) }
    }

    /// TODO rows minus the ones already assigned to you, capped at the configured maximum.
    ///
    /// The section answers "what would I pick up next", so a ticket that is already yours is not a
    /// candidate — it is work in hand, and the status groups above are already showing it.
    ///
    /// A nil `me` — the identity lookup failed — filters nothing. Dropping rows because we could
    /// not establish who you are would hide work with nothing on screen to explain the gap; one row
    /// too many is the safer way to be wrong, and is what the section did before this filter.
    static func todoRows(_ issues: [Issue], excluding me: JiraUser?, limit: Int?) -> [Issue] {
        let rows = issues.filter { !($0.fields.assignee?.isSame(as: me) ?? false) }
        guard let limit, limit > 0 else { return rows }
        return Array(rows.prefix(limit))
    }

    /// Whether to offer "Move Multiple Issues…" at all.
    ///
    /// Rows in hand, from either search, or a backlog search that may still deliver some — the last
    /// clause is what stops the item blinking out for the moments of a refresh. An answered-empty
    /// backlog with an empty main list is false: the dialog would open onto nothing.
    static func shouldOfferBulkMove(main: [Issue], backlog: TodoBacklogState) -> Bool {
        !main.isEmpty || !backlog.issues.isEmpty || backlog.gap != nil
    }

    /// The backlog state a refresh should start from, given whether it started a search.
    ///
    /// A refresh over rows we already have **keeps them**. Dropping back to `.loading` on every
    /// timer tick would open a window on each one where the bulk dialog's To Do bucket blanks and it
    /// tells the user to reopen — for data it is holding and could have shown. A previous failure is
    /// not kept: this refresh is a fresh attempt, and `.loading` is the true state of it.
    static func todoBacklogAtRefresh(
        searchStarted: Bool, current: TodoBacklogState
    ) -> TodoBacklogState {
        guard searchStarted else { return .unconfigured }
        if case .loaded = current { return current }
        return .loading
    }

    /// The candidate list the bulk-move dialog works from: the rendered main list plus the TODO
    /// backlog rows, deduplicated by key.
    ///
    /// The dedupe is not defensive padding — the two searches genuinely overlap, which is why
    /// `todoRows` and `recentlySeenRows` exist at all. `todoRows` drops tickets already assigned to
    /// you and that covers most of it, but only when the `/myself` lookup succeeded (a nil `me`
    /// filters nothing, deliberately), and the TODO JQL is the user's own text and may be scoped
    /// wider than the main query. Two `Issue` values under one key would render two checkbox rows
    /// for one ticket and then transition it twice in the same batch.
    ///
    /// Main-list order first, and main wins a collision: it is the copy already on screen above, and
    /// the copy whose status grouping the user just read.
    static func bulkMoveCandidates(main: [Issue], backlog: [Issue]) -> [Issue] {
        var seen = Set(main.map(\.key))
        // `insert` reports whether it was new, so this also drops a key repeated inside `backlog`.
        return main + backlog.filter { seen.insert($0.key).inserted }
    }

    /// What a completed TODO search leaves behind.
    ///
    /// A failure with rows already in hand **keeps them and shows no notice** — stale beats absent
    /// for a backlog rollup, and a rollup one refresh out of date is not worth interrupting a bulk
    /// move over. The failure is surfaced only when there is nothing to keep, and then it is
    /// recorded as a failure rather than as an answered, empty backlog.
    static func todoBacklogAfterFetch(
        rows: [Issue], searchFailed: Bool, current: TodoBacklogState
    ) -> TodoBacklogState {
        guard searchFailed else { return .loaded(rows) }
        if case .loaded = current { return current }
        return .failed
    }

    /// The candidate keys that came only from the TODO backlog. Drives the dialog's row marker, and
    /// tells it which from-status holds back its auto-check — see `BulkMoveDialog.autoCheckedKeys`.
    static func backlogOnlyKeys(main: [Issue], backlog: [Issue]) -> Set<String> {
        Set(backlog.map(\.key)).subtracting(main.map(\.key))
    }

    /// How many rows to ask for when a section filters its results after the search, so the
    /// configured cap survives the filter. Shared by TODO and Recently Approved, which over-fetch
    /// for the same reason and must not drift apart.
    ///
    /// Headroom, not a guarantee — if the filtered-out rows outnumber it the section shows fewer
    /// than the cap rather than paging, which is the right trade for a menu.
    ///
    /// Saturating rather than plain arithmetic because "TODO Max Results" and "Recently Approved
    /// Max Results" are both free-text fields, so `Int.max` parses straight out of either. A trap
    /// here is unrecoverable: the crash lands on the refresh that runs at launch, so Preferences
    /// never opens again to take the bad value back out.
    static func overFetchCount(_ wanted: Int) -> Int {
        let (doubled, overflowed) = wanted.multipliedReportingOverflow(by: 2)
        return overflowed ? Int.max : max(doubled, wanted + 5)
    }

    /// A section's "Max Results" setting as a number, or nil when it isn't one.
    ///
    /// The trim is the point. These are free-text fields, and a pasted " 15 " parsed to nil before
    /// this existed — which on the TODO side meant Jira received a non-integer `maxResults` and the
    /// configured cap was not honoured at all. It now also feeds the client-side cap, where a
    /// dropped trim would produce an uncapped menu rather than a visible parse error.
    static func maxResultsSetting(_ raw: String) -> Int? {
        Int(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The TODO search's `maxResults`, or nil when there is no number to scale.
    static func todoFetchSize(_ wanted: Int?) -> String? {
        guard let wanted, wanted > 0 else { return nil }
        return String(overFetchCount(wanted))
    }

    /// A configured section's query, or nil when it is switched off. Empty means absent rather than
    /// unfiltered — a section showing every closed ticket in the instance would be worse than none.
    /// The TODO query: the Dashboard board's To Do column when the Dashboard URL is a board, else
    /// the TODO JQL setting. nil means the search can't be run this refresh and counts as a failed
    /// search, so the section keeps what it last showed.
    private func resolveTodoQuery(
        board: BoardTodoQuery.BoardRef?,
        fallback: String?,
        completion: @escaping (String?) -> Void
    ) {
        guard let board else {
            completion(fallback)
            return
        }
        jiraClient.getBoardTodoJQL(board: board) { result in
            completion(AppDelegate.todoQuery(boardResult: result, fallback: fallback))
        }
    }

    /// A board that can't be read this refresh must not fall back to the TODO JQL: that would show
    /// a different list until the next refresh. Only a board with no usable To Do column does.
    static func todoQuery(boardResult: JiraClient.BoardTodoJQLResult, fallback: String?) -> String? {
        switch boardResult {
        case .success(let jql): return jql
        case .notApplicable: return fallback
        case .failure: return nil
        }
    }

    static func configuredQuery(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Adds the Recently Closed section under TODO: tickets the user's query returns, each showing its
    /// PRs — including merged and closed ones, which for a finished ticket are the artifact worth seeing.
    ///
    /// Submenus are the full per-issue set, same as everywhere else. Done is not the end of a
    /// ticket's life: a workflow that offers a way back out of it says so through the transitions
    /// endpoint like any other status, and a closed ticket still takes a comment or an attachment —
    /// evidence tends to arrive after the fact, not before. A workflow with no outgoing transitions
    /// from Done simply renders no transition block, which is the same thing this section did before.
    ///
    /// Submenus are built on first open — see `LazyMenuDelegate` for why that matters at a request per
    /// ticket.
    private func appendRecentlyClosedSection(_ pending: PendingSection<[Issue]>) {
        let separator = NSMenuItem.separator()
        let header = AppDelegate.makeSectionHeader(title: "Recently Closed", symbolName: "checkmark.seal")
        menu.addItem(separator)
        menu.addItem(header)

        pending.onReady { [weak self] issues in
            guard let self else { return }
            guard self.menu.index(of: header) != -1 else { return }
            guard !issues.isEmpty else {
                self.menu.removeItem(header)
                if self.menu.index(of: separator) != -1 { self.menu.removeItem(separator) }
                return
            }

            let closedMenu = NSMenu()
            var rows: [(NSMenuItem, Issue)] = []
            for issue in issues {
                // No assignee highlight: this query is usually scoped to one person, where green would be
                // green on every row and carry nothing.
                let row = self.makeIssueRow(for: issue, showStatus: true)
                closedMenu.addItem(row)
                rows.append((row, issue))
            }
            let delegate = LazyMenuDelegate {
                for (row, issue) in rows {
                    self.attachIssueSubmenu(to: row, issue: issue, onPRsCollected: nil)
                }
            }
            closedMenu.delegate = delegate
            self.submenuDelegates.append(delegate)
            header.submenu = closedMenu
        }
    }

    /// Adds the Recently Seen section under Recently Closed: tickets you moved that are now someone
    /// else's, so they are no longer anywhere else in this menu.
    ///
    /// The status is the point of the row — it is what you changed — so it renders like Recently
    /// Closed's does, from the user's own status colours.
    ///
    /// Submenus are the full per-issue set, the same one the main list and TODO get. These tickets are
    /// someone else's but they are still open and still moving, and handing one off is not a reason to
    /// make it read-only from here — this is often the only place it still appears.
    ///
    /// The transitions come from Jira's per-issue endpoint, so they are already the ones valid for
    /// that ticket in that status and nothing narrows them on this side.
    ///
    /// Note what Jira's permissions do *not* cover: with its checkbox left on, a user-field shortcut
    /// mirrors to GitHub — assigning the viewer (not the assignee) to the PR and rewriting its
    /// requested reviewers, dropping any that are in the mapping file but not on the ticket. See
    /// `mirrorReviewersToGithub`. Documented rather than defaulted off for this section alone, since
    /// TODO carries the same exposure on rows that are, by its own filter, not the viewer's either.
    private func appendRecentlySeenSection(_ pending: PendingSection<[Issue]>) {
        let separator = NSMenuItem.separator()
        let header = AppDelegate.makeSectionHeader(title: "Recently Seen", symbolName: "eye")
        menu.addItem(separator)
        menu.addItem(header)

        pending.onReady { [weak self] issues in
            guard let self else { return }
            guard self.menu.index(of: header) != -1 else { return }
            let rowsToShow = AppDelegate.recentlySeenRows(issues, alreadyShown: self.lastIssues)
            guard !rowsToShow.isEmpty else {
                self.menu.removeItem(header)
                if self.menu.index(of: separator) != -1 { self.menu.removeItem(separator) }
                return
            }

            let seenMenu = NSMenu()
            var rows: [(NSMenuItem, Issue)] = []
            for issue in rowsToShow {
                // No assignee highlight: by definition nobody here is you, so green would say nothing.
                let row = self.makeIssueRow(for: issue, showStatus: true)
                seenMenu.addItem(row)
                rows.append((row, issue))
            }
            let delegate = LazyMenuDelegate {
                for (row, issue) in rows {
                    self.attachIssueSubmenu(to: row, issue: issue, onPRsCollected: nil)
                }
            }
            seenMenu.delegate = delegate
            self.submenuDelegates.append(delegate)
            header.submenu = seenMenu
        }
    }

    /// Adds the TODO section — a backlog rollup whose submenu lists the tickets matching the
    /// user's TODO JQL in board order, each carrying the same submenu it would have in the main
    /// ticket list.
    ///
    /// Only the ticket rows are built up front; their submenus are populated the first time the
    /// TODO menu is opened (see `LazyMenuDelegate`). Removes the section when the query comes
    /// back empty, and drops results whose item a newer refresh already discarded.
    private func appendTodoSection(_ pending: PendingSection<[Issue]>) {
        let separator = NSMenuItem.separator()
        let todoItem = AppDelegate.makeSectionHeader(title: "TODO", symbolName: "checklist.unchecked")
        menu.addItem(separator)
        menu.addItem(todoItem)

        pending.onReady { [weak self] issues in
            guard let self else { return }
            guard self.menu.index(of: todoItem) != -1 else { return }
            guard !issues.isEmpty else {
                self.menu.removeItem(todoItem)
                if self.menu.index(of: separator) != -1 { self.menu.removeItem(separator) }
                return
            }

            let todoMenu = NSMenu()
            var rows: [(NSMenuItem, Issue)] = []
            for issue in issues {
                let row = self.makeIssueRow(for: issue, highlightAssigned: true)
                todoMenu.addItem(row)
                rows.append((row, issue))
            }
            let delegate = LazyMenuDelegate {
                for (row, issue) in rows {
                    self.attachIssueSubmenu(to: row, issue: issue, onPRsCollected: nil)
                }
            }
            todoMenu.delegate = delegate
            self.submenuDelegates.append(delegate)
            todoItem.submenu = todoMenu
        }
    }

    /// Builds the header item for a section whose rows arrive asynchronously (TODO, PRs Without
    /// Tickets), carrying a placeholder submenu with a single disabled "Waiting on data…" row.
    ///
    /// That placeholder submenu is load-bearing, not decoration. NSMenu's automatic enabling
    /// latches: an item with no action and no submenu is disabled by the first enabling pass —
    /// which AppKit runs when the menu is opened — and attaching a submenu afterwards does *not*
    /// bring it back, no matter how many enabling passes follow. So a section header added bare
    /// and filled in from a network completion renders greyed out and stays that way for the rest
    /// of that menu's life whenever the user reopens the menu before the data lands, which is
    /// exactly what happens on a manual Refresh (the click closes the menu; they reopen it right
    /// away). Shipping the header with a submenu already attached keeps it enabled through every
    /// enabling pass, and turns the wait into visible "Waiting on data…" instead of a dead label.
    ///
    /// Callers replace `submenu` wholesale once their data arrives; the item stays enabled across
    /// the swap. A section with nothing to show still has to remove its header — leaving an empty
    /// submenu behind would render an enabled header that opens onto nothing.
    ///
    /// The row is deliberately static text rather than a spinner. An open NSMenu runs a modal
    /// tracking run loop (`NSEventTrackingRunLoopMode`), and NSProgressIndicator does not animate
    /// in it: measured 1 distinct frame across 28 samples over ~2.2s of tracking, unchanged by
    /// `usesThreadedAnimation` or by forcing the view layer-backed. A spinner stopped mid-frame
    /// reads as a hung app — strictly worse than saying nothing is wrong. Motion *is* achievable
    /// by driving it ourselves from a Timer registered in `.common` mode (a `.default` timer never
    /// fires while tracking: 0 ticks vs 18 in the same window), but that means either a custom
    /// `NSMenuItem.view`, which doesn't pick up standard menu row metrics or highlighting and so
    /// wouldn't match the real rows it's replaced by, or a live repeating timer whose lifetime has
    /// to be tied to a placeholder that exists for barely a second. Neither is worth it for a wait
    /// this short; the honest fix for the wait is to shorten it, not to decorate it.
    static func makeSectionHeader(title: String, symbolName: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        let placeholder = NSMenu()
        let waitingRow = NSMenuItem(title: "Waiting on data…", action: nil, keyEquivalent: "")
        waitingRow.isEnabled = false
        placeholder.addItem(waitingRow)
        item.submenu = placeholder
        return item
    }

    /// One status group of the main menu: the clickable header and the rows that belong under it.
    ///
    /// The two travel together because the header copies the rows' keys. Handing the caller a header
    /// and a separate array would let it render one order and copy another — a drift no test of
    /// either piece alone can see, since both would still be individually correct.
    struct StatusGroup {
        let header: NSMenuItem
        let issues: [Issue]
    }

    /// Builds a status group: orders the issues the way the board does, then heads them with a row
    /// that copies exactly those keys in exactly that order.
    static func statusGroup(
        status: String,
        issues: [Issue],
        ranks: [String: String],
        color: NSColor?,
        baseUrl: String
    ) -> StatusGroup {
        let ordered = orderedInStatusGroup(issues, ranks: ranks)
        return StatusGroup(
            header: makeStatusHeader(status: status, issues: ordered, color: color, baseUrl: baseUrl),
            issues: ordered
        )
    }

    /// What a click on a status header copies. Keys or browse URLs, one per line or all on one line,
    /// picked by the modifiers held at the moment of the click.
    ///
    /// The two modifiers are independent and compose: command picks the separator, option picks
    /// whether keys or URLs are listed. Holding neither is the plain case.
    enum StatusCopyFormat {
        case keysSpaced
        case keysLined
        case urlsSpaced
        case urlsLined

        /// Only command and option are consulted. Anything else held at the same time — shift,
        /// control, caps lock, a function key, or a device-dependent bit — is ignored rather than
        /// blocking the copy, since a stray modifier should not turn a click into nothing.
        static func forModifiers(_ modifiers: NSEvent.ModifierFlags) -> StatusCopyFormat {
            let wantsURLs = modifiers.contains(.option)
            let wantsLines = modifiers.contains(.command)
            switch (wantsURLs, wantsLines) {
            case (false, false): return .keysSpaced
            case (false, true):  return .keysLined
            case (true, false):  return .urlsSpaced
            case (true, true):   return .urlsLined
            }
        }

        var separator: String { self == .keysLined || self == .urlsLined ? "\n" : " " }
        var listsURLs: Bool { self == .urlsSpaced || self == .urlsLined }
    }

    /// The keys a status header was built over, and what is needed to turn them into URLs. Carried on
    /// the menu item because the format is not known until the click.
    struct StatusCopyPayload {
        let keys: [String]
        let baseUrl: String
    }

    /// The text a click copies, for the modifiers held.
    ///
    /// Derives URLs from the keys rather than carrying a second list, so the two can never disagree
    /// about which tickets are in the group or what order they are in.
    static func statusCopyText(_ payload: StatusCopyPayload, modifiers: NSEvent.ModifierFlags) -> String {
        let format = StatusCopyFormat.forModifiers(modifiers)
        let lines = format.listsURLs
            ? payload.keys.map { browseURL(forKey: $0, baseUrl: payload.baseUrl) }
            : payload.keys
        return lines.joined(separator: format.separator)
    }

    /// The coloured status row that heads each group in the main menu, e.g. "QA".
    ///
    /// Clicking it copies every key under it, in the order `issues` is already in. Callers go through
    /// `statusGroup`, which is what guarantees that order is also the order the rows are drawn in.
    ///
    /// Unlike `makeSectionHeader` this needs no placeholder submenu: its own action is what keeps it
    /// clear of NSMenu's enabling latch, the same trick `makeIssueRow` uses. Before it had one the row
    /// was a bare `action: nil` item and AppKit disabled it on the first `update()`, which is why the
    /// status rows used to be inert. Making it clickable also makes it render as enabled — a status
    /// with no colour configured, which is every status until the user sets one, goes from the dimmed
    /// disabled label colour to full strength.
    static func makeStatusHeader(
        status: String,
        issues: [Issue],
        color: NSColor?,
        baseUrl: String
    ) -> NSMenuItem {
        let keys = issues.map(\.key)
        let item = NSMenuItem(
            title: status,
            action: keys.isEmpty ? nil : #selector(AppDelegate.copyStatusList(_:)),
            keyEquivalent: ""
        )
        item.representedObject = StatusCopyPayload(keys: keys, baseUrl: baseUrl)
        if !keys.isEmpty {
            // Nothing in the row's text says it copies, and the modifiers are invisible on top of
            // that, so the tooltip carries both. "combine for both" rather than spelling out all
            // four: the two modifiers are independent, so naming them and saying they compose is
            // shorter than a four-line matrix and describes the same thing.
            item.toolTip = "Copy \(keys.count) issue\(keys.count == 1 ? "" : "s")"
                + "  (⌘ one per line · ⌥ URLs · combine for both)"
        }
        if let color {
            item.attributedTitle = NSAttributedString(string: status, attributes: [.foregroundColor: color])
        }
        return item
    }

    /// One coloured run of text inside a segment of the ownership line.
    typealias OwnershipRun = (text: String, color: NSColor)

    /// The "who owns this" line for a PR row, as segments the caller joins with a separator. A segment is
    /// itself a list of runs so a reviewer's name and their review state can differ in colour.
    ///
    /// Empty for a nil status, and the reviewer half is omitted when the reviewer connections were
    /// absent: "unassigned" and "no reviewers" are claims, and a read that didn't arrive cannot support
    /// them.
    static func ownershipSegments(status: GithubPRStatus?) -> [[OwnershipRun]] {
        guard let status else { return [] }
        return ownershipSegments(
            assignees: status.assignees,
            pendingReviewers: status.pendingReviewers,
            reviews: status.reviews
        )
    }

    static func ownershipSegments(
        assignees: [String],
        pendingReviewers: [String]?,
        reviews: [PRReview]?
    ) -> [[OwnershipRun]] {
        // Green for "someone is on this" is the meaning the TODO rows already gave systemGreen; yellow
        // answers the same question for the other role.
        var segments: [[OwnershipRun]] = []
        if assignees.isEmpty {
            segments.append([(text: "unassigned", color: Self.ownershipAbsent)])
        } else {
            let label = assignees.count == 1 ? "assignee: " : "assignees: "
            segments.append([
                (text: label, color: Self.ownershipMetadata),
                (text: assignees.joined(separator: ", "), color: .systemGreen),
            ])
        }

        // Grouped by state rather than one segment per reviewer, so a shared state is named once —
        // "approved: jdoe, alice" — and each segment reads "label: name" like the assignee one above.
        // An ordered array rather than a dictionary: the groups appear in the order their state was first
        // seen, and merging by word means a pending group cannot duplicate a review group of the same name.
        var grouped: [(word: String, logins: [String])] = []
        func group(_ word: String, _ login: String) {
            if let index = grouped.firstIndex(where: { $0.word == word }) {
                grouped[index].logins.append(login)
            } else {
                grouped.append((word: word, logins: [login]))
            }
        }
        for review in reviews ?? [] {
            guard let word = Self.reviewStateWord(review.state) else { continue }
            group(word, review.login)
        }
        for login in pendingReviewers ?? [] {
            group(Self.pendingStateWord, login)
        }

        let reviewerSegmentStart = segments.count
        for entry in grouped {
            // The state word stays grey. Line 3 already renders the review decision at #2DA44E, which is
            // near-identical to systemGreen, so colouring this label would put two indistinguishable
            // greens on one line meaning different things.
            segments.append([
                (text: entry.word + ": ", color: Self.ownershipMetadata),
                (text: entry.logins.joined(separator: ", "), color: .systemYellow),
            ])
        }

        // Keyed on what actually rendered rather than on the input arrays: a PR whose only review was
        // dismissed has reviews and yet nothing to show for them, and a silent gap reads as "didn't load".
        // Withheld entirely when either connection was absent, since then nothing is known to report.
        if segments.count == reviewerSegmentStart, reviews != nil, pendingReviewers != nil {
            segments.append([(text: "no reviewers", color: Self.ownershipAbsent)])
        }
        return segments
    }

    /// The colour the rest of a PR row's metadata uses.
    ///
    /// Semantic, not a fixed grey: the menu is glass from macOS 26 and its luminance follows the window
    /// behind it — #2B2B2B to #7B7B7B in dark mode on 27.0. The `#888888` this was measured 1.19:1
    /// there; this measures 2.41:1 worst, 5.37:1 best.
    static let ownershipMetadata = NSColor.secondaryLabelColor

    /// Nobody is on it. Amber rather than grey so an unowned PR still catches the eye.
    ///
    /// A pair because one amber cannot hold both appearances on glass; light is unchanged, dark goes
    /// 1.06:1 to 2.32:1. The dark value is the *only* point that clears the palette's ΔE00 22 while
    /// staying legible: lifting the old hue straight up lands on the reviewer yellow drawn beside it
    /// (#FFBA66 measured 16.3), and everything legible enough sits near the metadata grey, which is
    /// also light now. 22.1 to its nearest neighbour, which is that grey at the pale end of the glass.
    static let ownershipAbsent = dynamicColor(light: "#BF6900", dark: "#FCAD8D")

    /// State word for reviewers who were asked and haven't answered.
    static let pendingStateWord = "pending"

    /// nil for states that carry no signal worth a row — DISMISSED, and anything GitHub adds later.
    static func reviewStateWord(_ state: String) -> String? {
        switch state.uppercased() {
        case "APPROVED":          return "approved"
        case "CHANGES_REQUESTED": return "requested changes"
        case "COMMENTED":         return "commented"
        default:                  return nil
        }
    }

    /// The menubar text beside the icon: the issue count, or ✕ when the fetch failed, so a zeroed
    /// count never masquerades as live data. A nil count *without* a failure is an unconfigured
    /// instance — or a 2xx body with no issues array — and stays "0", matching what a fresh
    /// install has always shown.
    static func statusBarCountTitle(issueCount: Int?, fetchFailed: Bool) -> String {
        fetchFailed ? "✕" : String(issueCount ?? 0)
    }

    /// What a user-field shortcut should read once its value is known.
    ///
    /// nil `users` is a **failed read**, and unknown is not empty: it keeps the configured label rather
    /// than claiming the field is free. Only a successful read of zero users may offer to add.
    static func userFieldMenuLabel(configured: String, users: [JiraUser]?) -> String {
        guard let users else { return configured }
        return users.isEmpty ? addFormLabel(configured) : configured
    }

    /// "Change Tester" → "Add Tester". Shortcut labels are free text, so anything that isn't the
    /// `Change ` prefix is left exactly as configured rather than guessed at.
    static func addFormLabel(_ label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "change "
        guard trimmed.count > prefix.count, trimmed.lowercased().hasPrefix(prefix) else { return label }
        return "Add " + trimmed.dropFirst(prefix.count)
    }

    /// The user's own `statusDisplay` colour for a status, or the metadata grey when they have no entry.
    ///
    /// Grey rather than dropping the status or inventing a colour: the status is information either way,
    /// and a colour nobody configured would be a claim about a mapping that does not exist.
    static func statusElementColor(status: String, displays: [StatusDisplay]) -> NSColor {
        displays.first { $0.name.caseInsensitiveCompare(status) == .orderedSame }?.nsColor
            ?? AppDelegate.ownershipMetadata
    }

    /// The colour an issue type renders in. Bug is red, Epic and initiatives take the deep purple, Task
    /// and Improvement take the light one, and anything else keeps the metadata grey — see
    /// `issueTypeDeepPurple` for why the two purples are written-out light/dark pairs instead of
    /// `systemPurple`, and what that pair costs.
    ///
    /// Still not a colour per type, though with Task on the light shade the greys below are now the
    /// minority. The row already carries the key blue, the assignee green or
    /// unassigned amber, the metadata grey and the hash glyph, and the hues left over are mostly ones
    /// that sit closer to those than these two do. Distance to the nearest colour the menu already uses,
    /// ΔE00 on the dark menu: red 25.3 and purple 31.1, against indigo 14.2 and cyan 20.5 (the key
    /// blue), brown 14.2 and orange 15.4 (the amber), mint 20.5 (the assignee green). Pink is clear of
    /// the menu at 28.5 but only 7.9 from the red Bug already needs. The candidates fall in two groups
    /// with an empty band between 20.6 and 25.2, and red and purple are the two above it — 35.6 apart
    /// from each other. The hues after them are not close behind by accident; they are what is left.
    ///
    /// Those figures are the system colours **as macOS 26.6.1 resolves them**, and Apple retunes them
    /// between releases — `systemIndigo` is `#5E5CE6` on macOS 15 and `#6D7CFF` on 26, which is the
    /// difference between clearing the bar and failing it. So the rejections are recorded against fixed
    /// values in the tests rather than re-derived from whatever OS runs them, and the claim that the two
    /// *shipped* colours still work is the part checked live.
    ///
    /// Which leaves the question of whether Task should be *some* colour. It should not: colouring the
    /// 2-in-3 majority spends the row's remaining contrast on the one value that carries no decision.
    /// Grey already says "an ordinary piece of work", and Bug and Epic then read at a glance instead of
    /// competing with four other coloured runs.
    ///
    /// Both are semantic system colours, so they resolve per appearance instead of being one fixed sRGB
    /// value. Contrast is 4.9:1 (red) and 4.6:1 (purple) on the dark menu; in light mode they are 3.6:1
    /// and 4.2:1, which is under AA but is where the grey they replace already sat (3.5:1).
    ///
    /// One adjacency this cannot police: Recently Closed rows put a status colour immediately after the
    /// type, and those are free hex the user picks. Colour a Done-category status red or purple and it
    /// will sit beside a red Bug or a purple Epic with three spaces between them.
    /// An explicit light/dark pair. Only for colours that must hold a measured distance from something
    /// else, where a system colour's freedom to be retuned is the problem rather than the point.
    private static func dynamicColor(light: String, dark: String) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark)
                : NSColor(hex: light)
        }
    }

    /// Two shades of one purple, far enough apart in lightness to read as two colours. Named for the
    /// shade rather than for a type, because which types take which is the part that moves: the deep one
    /// is Epic and initiatives, the light one is Task and Improvement.
    ///
    /// Hand-written pairs rather than `systemPurple`, for two reasons that both had to be measured.
    /// With the deep shade left on `systemPurple` there is *no* lighter purple at all in light mode:
    /// clearing ΔE00 22 from it needs Lab L≥86, which is 1.9:1 on white against a 3:1 floor. The deep
    /// one has to go deeper to make the room, and once it is a chosen value the system colour is no
    /// longer what is being used. And a pair this close cannot sit on colours Apple retunes between
    /// releases — `systemPurple` is `#BF5AF2` on macOS 15 and `#DB34F2` on 26, and this margin does not
    /// survive that kind of drift unnoticed.
    ///
    /// Measured in four environments — both appearances against both OS palettes. Deep to light is
    /// ΔE00 24.6 dark and 26.9 light; the nearest either comes to anything else the menu draws is 26.4,
    /// which includes the key blue those rows also carry. Contrast is 4.6:1 and 10.6:1 on the dark menu,
    /// 10.1:1 and 3.5:1 on white — the last matching the #888888 metadata grey of the time, since
    /// replaced by `secondaryLabelColor`.
    ///
    /// Two consequences, both chosen rather than overlooked. On the dark menu the lighter colour is the
    /// *louder* one, so Task and Improvement carry more visual weight than Epic — the reverse of their
    /// importance, and unavoidable once lightness is the axis. And with Task on the light shade the
    /// majority of rows are coloured, which is the opposite of the restraint the rest of this palette
    /// is built on; the grey below is now the exception rather than the rule.
    static let issueTypeDeepPurple = dynamicColor(light: "#70008D", dark: "#DB34F2")
    static let issueTypeLightPurple = dynamicColor(light: "#DD37F4", dark: "#FFB5FF")
    /// `systemRed` as macOS 27 resolves it, pinned because Apple moves the system red between releases
    /// and the palette's margins were measured against this one. macOS 15's #FF453A sits ΔE00 21.4 from
    /// the dark unassigned amber, under the bar; this dark value clears it at 22.2.
    static let issueTypeRed = dynamicColor(light: "#FF383C", dark: "#FF4245")

    static func issueTypeColor(_ typeName: String) -> NSColor {
        let name = typeName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name == "bug" { return issueTypeRed }
        // The two ordinary work types the menu is mostly made of. Same shade because they are the same
        // kind of thing to whoever is scanning the row — which is the whole reason they share one.
        if name == "task" || name == "improvement" { return issueTypeLightPurple }
        // Epics and initiatives hold other work rather than being work, which is the distinction the
        // deeper shade marks. They share it: which kind it is, the word already says. Matched by
        // suffix because "Initiative" is a naming convention rather than one fixed type — instances
        // qualify it with their own word, and no instance's vocabulary belongs in this source.
        if name == "epic" || name.hasSuffix("initiative") { return issueTypeDeepPurple }
        return AppDelegate.ownershipMetadata
    }

    /// Opt-in because green only means something in TODO, where the rule is "top-ranked *unassigned*
    /// ticket" and so green reads as taken-skip-it; the status-grouped rows are all the user's own
    /// tickets and would be green throughout.
    static func assigneeSegment(
        displayName: String?,
        highlightAssigned: Bool
    ) -> (text: String, color: NSColor) {
        let grey = Self.ownershipMetadata
        guard let displayName else { return ("Unassigned", grey) }
        return (displayName, highlightAssigned ? .systemGreen : grey)
    }

    /// Builds the two-line ticket row: truncated summary, then `#KEY · assignee · type`.
    /// Clicking opens the ticket in the browser. The submenu is attached separately by
    /// `attachIssueSubmenu` so callers can decide when to pay for it.
    ///
    /// The row's own action is what keeps it out of NSMenu's enabling latch while it is still
    /// waiting for that submenu — see `LazySectionSubmenuTests`, which is why this is reachable
    /// from the tests.
    func makeIssueRow(
        for issue: Issue,
        highlightAssigned: Bool = false,
        showStatus: Bool = false
    ) -> NSMenuItem {
        let assignee = AppDelegate.assigneeSegment(
            displayName: issue.fields.assignee?.displayName, highlightAssigned: highlightAssigned
        )
        let issueItem = NSMenuItem(title: "", action: #selector(self.openLink), keyEquivalent: "")
        let title = NSMutableAttributedString(string: "")
            .appendString(string: issue.fields.summary.trunc(length: 50))
            .appendNewLine()
            .appendIcon(iconName: "hash", color: AppDelegate.ownershipMetadata)
            .appendString(
                string: issue.key,
                color: AppDelegate.isHighlightedKey(issue.key)
                    ? AppDelegate.issueKeyColor
                    : AppDelegate.ownershipMetadata
            )
            .appendSeparator()
            .appendString(string: assignee.text, color: assignee.color)
            .appendSeparator()
            .appendString(
                string: issue.fields.issuetype.name,
                color: AppDelegate.issueTypeColor(issue.fields.issuetype.name)
            )
        if showStatus {
            title
                .appendSeparator()
                .appendString(
                    string: issue.fields.status.name,
                    color: AppDelegate.statusElementColor(
                        status: issue.fields.status.name, displays: statusDisplay
                    )
                )
        }
        // Last on the metadata line, past the issue type and the status. The row is scanned
        // left-to-right for the summary and then the key, and a marker ahead of either pushes both
        // off the edge the eye starts from; trailing, it reads as an annotation on the row rather
        // than a change to how the row begins.
        //
        // Only a known flag gets a marker. Unknown renders like unflagged here, unlike the menu
        // label — a row has no third appearance to offer, and a "we didn't ask" glyph on tickets
        // whose field isn't on their screen would be permanent noise on every one of them. The
        // label is where the three-state distinction is load-bearing, because that is the one that
        // proposes an action; see `flagItemTitle`.
        if issueFlags[issue.key] == true {
            title
                .appendSeparator()
                .appendImage(AppDelegate.flagRowImage)
        }
        issueItem.attributedTitle = title
        issueItem.representedObject = URL(
            string: AppDelegate.browseURL(forKey: issue.key, baseUrl: self.baseUrl)
        )
        return issueItem
    }

    /// The flag marker for a ticket row.
    ///
    /// Inline in the attributed title rather than `NSMenuItem.image`. The image slot is fixed at the
    /// leading edge, ahead of the summary — and NSMenu sizes one image gutter per menu, so a single
    /// flagged ticket indents every row of a submenu that holds ticket rows only (TODO and the
    /// history sections). An attachment costs neither.
    ///
    /// Explicitly non-template with a palette colour. A template image is repainted in the menu's
    /// own label colour, which would make the flag black-on-light and white-on-dark — legible, but
    /// indistinguishable from an ordinary glyph. `.systemRed` is dynamic, so it stays legible in
    /// both appearances without a second asset.
    ///
    /// The palette configuration survives into the text attachment — the drawn glyph is red, not the
    /// label colour, confirmed by rasterising the row and sampling it (`FlagRowMarkerTests`).
    static let flagRowImage: NSImage? = {
        let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
        let image = NSImage(systemSymbolName: "flag.fill", accessibilityDescription: "Flagged")?
            .withSymbolConfiguration(config)
        image?.isTemplate = false
        return image
    }()

    /// Fetches the ticket's transitions and linked PRs, then hangs the full per-issue submenu
    /// off `item`: transitions, the copy shortcuts, comment/flag/upload, the configured
    /// user-field shortcuts (whose current values load lazily on hover), and PR rows.
    ///
    /// `onPRsCollected` receives the merged PR list so the main-menu path can feed the
    /// PRs Without Tickets exclusion set. Only the main list passes it. The three lazy sections
    /// (TODO, Recently Closed, Recently Seen) pass nil: their rows are populated on first hover and
    /// may never be opened at all, so the exclusion set can't wait on work that might not happen.
    private func attachIssueSubmenu(
        to item: NSMenuItem,
        issue: Issue,
        onPRsCollected: (([JiraPullRequest]) -> Void)?
    ) {
        jiraClient.getTransitionsByIssueKey(issueKey: issue.key) { transitions in
            AppDelegate.rememberTransitionNames(transitions.map(\.name))
            let issueMenu = NSMenu()
            item.submenu = issueMenu
            if !transitions.isEmpty {
                let header = NSMenuItem(title: "Transition to...", action: nil, keyEquivalent: "")
                issueMenu.addItem(header)
                for transition in transitions {
                    let transitionItem = NSMenuItem(title: transition.name, action: #selector(self.transitionIssue), keyEquivalent: "")
                    transitionItem.representedObject = [issue.key, transition.id, transition.name]
                    issueMenu.addItem(transitionItem)
                }
                issueMenu.addItem(.separator())
            }

            let linkedRows = AppDelegate.linkedTicketRows(for: issue)
            for row in linkedRows {
                let linkedItem = NSMenuItem(title: row.title, action: #selector(self.openLink), keyEquivalent: "")
                if let color = AppDelegate.linkedRowColor(row.role) {
                    linkedItem.attributedTitle = AppDelegate.linkedRowTitle(row.title, key: row.key, labelColor: color)
                }
                linkedItem.representedObject = URL(
                    string: AppDelegate.browseURL(forKey: row.key, baseUrl: self.baseUrl)
                )
                issueMenu.addItem(linkedItem)
            }
            if !linkedRows.isEmpty {
                issueMenu.addItem(.separator())
            }

            let copyKeyItem = NSMenuItem(title: "Copy Key", action: #selector(self.copyToClipboard), keyEquivalent: "")
            copyKeyItem.representedObject = issue.key
            issueMenu.addItem(copyKeyItem)

            let copyURLItem = NSMenuItem(title: "Copy URL", action: #selector(self.copyToClipboard), keyEquivalent: "")
            copyURLItem.representedObject = AppDelegate.browseURL(forKey: issue.key, baseUrl: self.baseUrl)
            issueMenu.addItem(copyURLItem)

            let copyTitleItem = NSMenuItem(title: "Copy Title", action: #selector(self.copyToClipboard), keyEquivalent: "")
            copyTitleItem.representedObject = issue.fields.summary
            issueMenu.addItem(copyTitleItem)

            let copyBranchItem = NSMenuItem(title: "Copy Branch Name", action: #selector(self.copyToClipboard), keyEquivalent: "")
            copyBranchItem.representedObject = AppDelegate.branchName(forKey: issue.key, title: issue.fields.summary)
            issueMenu.addItem(copyBranchItem)

            let copyPRItem = NSMenuItem(title: "Copy PR Name", action: #selector(self.copyToClipboard), keyEquivalent: "")
            copyPRItem.representedObject = "[\(issue.key)] \(issue.fields.summary)"
            issueMenu.addItem(copyPRItem)

            issueMenu.addItem(.separator())

            let addCommentItem = NSMenuItem(title: "Add Comment", action: #selector(self.addCommentToIssue), keyEquivalent: "")
            addCommentItem.representedObject = issue.key
            issueMenu.addItem(addCommentItem)

            if !self.flagFieldId.trimmingCharacters(in: .whitespaces).isEmpty {
                let flagged = self.issueFlags[issue.key]
                let flagItem = NSMenuItem(
                    title: AppDelegate.flagItemTitle(flagged: flagged),
                    action: flagged == true
                        ? #selector(self.removeFlagFromIssue)
                        : #selector(self.addFlagToIssue),
                    keyEquivalent: ""
                )
                flagItem.representedObject = issue.key
                issueMenu.addItem(flagItem)
            }

            let uploadItem = NSMenuItem(title: "Upload Files", action: #selector(self.openUploadFiles), keyEquivalent: "")
            uploadItem.representedObject = issue.key
            issueMenu.addItem(uploadItem)

            let shortcuts = self.userFieldShortcuts.filter {
                !$0.label.trimmingCharacters(in: .whitespaces).isEmpty &&
                !$0.fieldId.trimmingCharacters(in: .whitespaces).isEmpty
            }
            let colorForStatus: (String) -> NSColor? = { [weak self] name in
                self?.statusDisplay.first {
                    $0.name.caseInsensitiveCompare(name) == .orderedSame
                }?.nsColor
            }
            var shortcutTargets: [IssueSubmenuDelegate.Target] = []
            for shortcut in shortcuts {
                let shortcutItem = NSMenuItem(title: shortcut.label, action: #selector(self.openUserFieldChange), keyEquivalent: "")
                shortcutItem.representedObject = IssueShortcutTarget(issueKey: issue.key, shortcut: shortcut)
                issueMenu.addItem(shortcutItem)
                // Per-shortcut override — e.g. always show "Change Reviewer" users
                // in the Review status color regardless of what status the ticket
                // is currently in.
                let overrideName = shortcut.colorFromStatus.trimmingCharacters(in: .whitespaces)
                let overrideColor = overrideName.isEmpty ? nil : colorForStatus(overrideName)
                shortcutTargets.append(.init(
                    fieldId: shortcut.fieldId,
                    label: shortcut.label,
                    color: overrideColor,
                    item: shortcutItem
                ))
            }
            if !shortcutTargets.isEmpty {
                let fallbackColor = colorForStatus(issue.fields.status.name)
                let delegate = IssueSubmenuDelegate(
                    issueKey: issue.key,
                    targets: shortcutTargets,
                    fallbackColor: fallbackColor,
                    jiraClient: self.jiraClient
                )
                issueMenu.delegate = delegate
                self.submenuDelegates.append(delegate)
            }

            self.jiraClient.getIssuePullRequests(issueId: issue.id) { prs in
                self.prsWithGithubFallback(prs, issueKey: issue.key) { merged in
                    onPRsCollected?(merged)
                    guard !merged.isEmpty else {
                        self.rememberPRLine(issueKey: issue.key, prs: [], statusByURL: [:])
                        return
                    }
                    self.fetchGithubStatuses(for: merged) { statusByURL in
                        DispatchQueue.main.async {
                            self.rememberPRLine(issueKey: issue.key, prs: merged, statusByURL: statusByURL)
                            issueMenu.addItem(.separator())
                            for pr in merged {
                                self.addPRMenuItem(pr: pr, ghStatus: statusByURL[pr.url], to: issueMenu)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Orders backlog tickets the way the board does: by Lexorank ascending when a rank field
    /// is configured. Unranked tickets sink below ranked ones, and ties keep the order Jira
    /// returned — so with no rank field set at all, any `ORDER BY` in the user's TODO JQL
    /// survives untouched.
    static func orderedByRank(_ issues: [Issue], ranks: [String: String]) -> [Issue] {
        issues.enumerated().sorted { lhs, rhs in
            let lr = ranks[lhs.element.key] ?? ""
            let rr = ranks[rhs.element.key] ?? ""
            if lr.isEmpty != rr.isEmpty { return !lr.isEmpty }
            if !lr.isEmpty && lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }

    /// Orders one status group the way the menu shows it: by Lexorank ascending (board order), with
    /// unranked tickets below the ranked ones and ties broken alphabetically by key.
    ///
    /// Not `orderedByRank`, which breaks ties by keeping the order Jira returned. This one breaks them
    /// by key instead. The difference is longstanding and its original reason is not recorded here;
    /// it is preserved rather than endorsed, and pinned by `StatusGroupOrderingTests`.
    ///
    /// Extracted because the status header copies these keys: the displayed order and the copied order
    /// are the same claim, and it is only worth making if it can be tested.
    static func orderedInStatusGroup(_ issues: [Issue], ranks: [String: String]) -> [Issue] {
        issues.sorted { lhs, rhs in
            let lr = ranks[lhs.key] ?? ""
            let rr = ranks[rhs.key] ?? ""
            if !lr.isEmpty && !rr.isEmpty { return lr < rr }
            if lr.isEmpty && rr.isEmpty {
                return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
            }
            return !lr.isEmpty
        }
    }

    @objc
    func transitionIssue(_ sender: NSMenuItem) {
        guard let parts = sender.representedObject as? [String], parts.count >= 2 else { return }
        let issueKey = parts[0]
        let transitionId = parts[1]
        let transitionName = parts.count >= 3 ? parts[2] : ""

        if let config = transitionPrompts.first(where: { $0.matches(transitionName: transitionName) }) {
            presentTransitionDialog(
                issueKey: issueKey,
                transitionId: transitionId,
                transitionName: transitionName,
                config: config
            )
            return
        }

        // The result-carrying overload, not the shorthand that discards it: a transition Jira
        // refuses changed nothing, and starting a catch-up schedule for it would spend five menu
        // rebuilds chasing a write that never happened.
        jiraClient.transitionIssue(
            issueKey: issueKey, to: transitionId, comment: nil, fieldUpdates: []
        ) { [weak self] result in
            DispatchQueue.main.async {
                if case .success = result { self?.refreshAfterWrite() }
            }
        }
    }

    @objc
    func openBulkMove(_ sender: NSMenuItem) {
        presentBulkMoveDialog()
    }

    /// Shared presenter for the transient SwiftUI dialogs (bulk-move, upload, flag,
    /// user-field, comment, transition): closes any previous instance, hosts the view in a
    /// fresh non-released window stored at `keyPath`, and brings it frontmost. Preferences
    /// and About keep their own presenters — different lifecycle (IUO windows, no onCancel
    /// plumbing) and a documented CA-commit workaround.
    private func presentDialog<V: View>(
        _ view: V,
        title: String,
        size: NSSize,
        window keyPath: ReferenceWritableKeyPath<AppDelegate, NSWindow?>
    ) {
        self[keyPath: keyPath]?.close()

        // Resizable so the window can follow its content. Without this a SwiftUI `.frame(minHeight:)`
        // cannot take effect: a non-resizable window keeps its content rect and clips instead, which is
        // how the bulk dialog ended up shorter than the section it had grown.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)

        // Growth stops at the screen. A dialog taller than the display would put its footer — and the
        // button the dialog exists for — somewhere unreachable.
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            window.maxSize = NSSize(width: visible.width, height: visible.height)
            let fitted = window.contentView?.fittingSize ?? size
            window.setContentSize(NSSize(
                width: min(max(size.width, fitted.width), visible.width),
                height: min(max(size.height, fitted.height), visible.height)
            ))
        }
        window.center()

        self[keyPath: keyPath] = window
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func presentBulkMoveDialog() {
        let backlog = self.todoBacklog.issues
        let candidates = AppDelegate.bulkMoveCandidates(main: self.lastIssues, backlog: backlog)
        let view = BulkMoveDialog(
            issues: candidates,
            backlogOnlyKeys: AppDelegate.backlogOnlyKeys(main: self.lastIssues, backlog: backlog),
            // Captured at open, not observed. Letting the candidate list grow under an open dialog
            // would move rows around a checkbox column the user is mid-way through, and could add
            // rows to a from-status whose set they had already settled.
            backlogGap: self.todoBacklog.gap,
            transitionPrompts: self.transitionPrompts,
            statusOrder: self.statusDisplay,
            showMirrorFor: { [weak self] fieldId in
                self?.shouldShowGithubMirrorCheckbox(forJiraFieldId: fieldId) ?? false
            },
            prLines: bulkPRLines,
            onSubmit: { [weak self] successfulKeys, users, failures, updateGithub, prActions in
                DispatchQueue.main.async {
                    self?.bulkMoveWindow?.close()
                    self?.bulkMoveWindow = nil
                    // Nothing moved means nothing to catch up with — a batch Jira refused outright
                    // still reports through the notification below.
                    if successfulKeys.isEmpty {
                        self?.refreshMenu()
                    } else {
                        self?.refreshAfterWrite()
                    }

                    let mirrorReviewers: () -> Void = {
                        guard updateGithub, let self else { return }
                        // One call per successfully-transitioned issue, each posting its own summary
                        // notification (issues without a linked PR are handled gracefully by
                        // `mirrorReviewersToGithub`).
                        for key in successfulKeys {
                            self.mirrorReviewersToGithub(issueKey: key, jiraReviewers: users)
                        }
                    }

                    guard let self, prActions.hasWork, !successfulKeys.isEmpty else {
                        mirrorReviewers()
                        sendNotification(body: AppDelegate.bulkPRActionsSummary(
                            movedKeys: successfulKeys, jiraFailures: failures, prResults: []
                        ))
                        return
                    }
                    // The moves are done and the window has closed, so the PR work reports through the
                    // notification — one summary for the batch rather than one per ticket.
                    // The mirror runs after the batch rather than alongside it: both write to the same
                    // repositories, and overlapping them is the concurrent-writes-to-one-repo shape the
                    // batch is sequential to avoid.
                    self.applyPRActionsForBatch(issueKeys: successfulKeys, actions: prActions) { results in
                        sendNotification(body: AppDelegate.bulkPRActionsSummary(
                            movedKeys: successfulKeys, jiraFailures: failures, prResults: results
                        ))
                        mirrorReviewers()
                    }
                }
            },
            onCancel: { [weak self] in
                self?.bulkMoveWindow?.close()
                self?.bulkMoveWindow = nil
            }
        )
        presentDialog(view, title: "Move Multiple Issues", size: NSSize(width: 600, height: 700), window: \.bulkMoveWindow)
        fillPRLines(for: bulkPRLines.issuesWithoutLine(candidates))
    }

    /// Fetches the PR line for candidates the menu has not answered for yet — the same three calls a
    /// menu row makes, so the dialog and the row cannot disagree. Rows fill in as each answer lands.
    private func fillPRLines(for issues: [Issue]) {
        for issue in issues {
            jiraClient.getIssuePullRequests(issueId: issue.id) { [weak self] prs in
                guard let self else { return }
                self.prsWithGithubFallback(prs, issueKey: issue.key) { merged in
                    self.fetchGithubStatuses(for: merged) { statusByURL in
                        self.rememberPRLine(issueKey: issue.key, prs: merged, statusByURL: statusByURL)
                    }
                }
            }
        }
    }

    private func rememberPRLine(issueKey: String, prs: [JiraPullRequest], statusByURL: [String: GithubPRStatus]) {
        let segments = BulkMoveDialog.prLineSegments(prs: prs, statusByURL: statusByURL)
        let openPRs = BulkMoveDialog.openPRs(prs: prs, statusByURL: statusByURL)
        DispatchQueue.main.async { self.bulkPRLines.record(segments, openPRs: openPRs, for: issueKey) }
    }

    @objc
    func addCommentToIssue(_ sender: NSMenuItem) {
        guard let issueKey = sender.representedObject as? String else { return }
        presentCommentDialog(issueKey: issueKey)
    }

    @objc
    func openUploadFiles(_ sender: NSMenuItem) {
        guard let issueKey = sender.representedObject as? String else { return }
        presentUploadDialog(issueKey: issueKey)
    }

    private func presentUploadDialog(issueKey: String) {
        let view = UploadFilesDialog(
            issueKey: issueKey,
            onSubmit: { [weak self] urls, comment, done in
                self?.jiraClient.uploadAttachments(
                    issueKey: issueKey,
                    files: urls,
                    comment: comment.isEmpty ? nil : comment
                ) { success in
                    DispatchQueue.main.async {
                        if success {
                            self?.uploadWindow?.close()
                            self?.uploadWindow = nil
                            self?.refreshMenu()
                        }
                        done(success)
                    }
                }
            },
            onCancel: { [weak self] in
                self?.uploadWindow?.close()
                self?.uploadWindow = nil
            }
        )
        presentDialog(view, title: "Upload: \(issueKey)", size: NSSize(width: 520, height: 540), window: \.uploadWindow)
    }

    /// The flag row's label for a known-flagged, known-unflagged, or unknown ticket.
    ///
    /// Unknown keeps "Add Flag" — the label the row has always carried — rather than guessing. The
    /// wrong guess in the other direction is the expensive one: "Remove Flag" on a ticket nobody has
    /// flagged would offer to undo something that was never done, and on a *flagged* ticket "Add
    /// Flag" merely re-writes the same single option, which Jira treats as a no-op.
    static func flagItemTitle(flagged: Bool?) -> String {
        flagged == true ? "Remove Flag" : "Add Flag"
    }

    @objc
    func addFlagToIssue(_ sender: NSMenuItem) {
        guard let issueKey = sender.representedObject as? String else { return }
        presentFlagDialog(issueKey: issueKey)
    }

    /// Clears the flag straight from the menu, with no dialog.
    ///
    /// Raising a flag opens `FlagDialog` because an impediment is a claim that wants a sentence of
    /// explanation, and the comment lands on the ticket where the next person reads it. Clearing one
    /// is the opposite: it is the removal of that claim, there is nothing to fill in — the dialog's
    /// only field would be a comment nobody is asking for — and its copy ("Marks the issue as
    /// Impediment") describes the other direction entirely. A form whose every field is optional is
    /// a confirmation step in disguise, and this is one field, undone by one more click.
    ///
    /// Failures still reach the user: `setFlag` reads the field back and notifies when the write
    /// didn't land, so there is no silent path here even without a dialog to keep open.
    @objc
    func removeFlagFromIssue(_ sender: NSMenuItem) {
        guard let issueKey = sender.representedObject as? String else { return }
        jiraClient.setFlag(issueKey: issueKey, flagFieldId: flagFieldId, flagged: false) { [weak self] success in
            DispatchQueue.main.async {
                if success { self?.refreshAfterWrite() }
            }
        }
    }

    private func presentFlagDialog(issueKey: String) {
        let view = FlagDialog(
            issueKey: issueKey,
            onSubmit: { [weak self] comment, done in
                guard let self else { done(false); return }
                self.jiraClient.setFlag(
                    issueKey: issueKey,
                    flagFieldId: self.flagFieldId,
                    flagged: true,
                    comment: comment.isEmpty ? nil : comment
                ) { success in
                    DispatchQueue.main.async {
                        if success {
                            self.flagWindow?.close()
                            self.flagWindow = nil
                            self.refreshAfterWrite()
                        }
                        done(success)
                    }
                }
            },
            onCancel: { [weak self] in
                self?.flagWindow?.close()
                self?.flagWindow = nil
            }
        )
        presentDialog(view, title: "Flag: \(issueKey)", size: NSSize(width: 480, height: 320), window: \.flagWindow)
    }

    @objc
    func openUserFieldChange(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? IssueShortcutTarget else { return }
        presentUserFieldDialog(issueKey: target.issueKey, shortcut: target.shortcut)
    }

    private func presentUserFieldDialog(issueKey: String, shortcut: UserFieldShortcut) {
        let showMirror = shouldShowGithubMirrorCheckbox(forJiraFieldId: shortcut.fieldId)
        let view = UserFieldDialog(
            issueKey: issueKey,
            shortcut: shortcut,
            showGithubMirrorCheckbox: showMirror,
            onSubmit: { [weak self] users, updateGithub, done in
                self?.jiraClient.setIssueUsers(
                    issueKey: issueKey,
                    fieldId: shortcut.fieldId,
                    users: users,
                    multi: shortcut.allowsMultiple
                ) { success in
                    DispatchQueue.main.async {
                        if success {
                            self?.userFieldWindow?.close()
                            self?.userFieldWindow = nil
                            self?.refreshAfterWrite()
                            if updateGithub {
                                self?.mirrorReviewersToGithub(issueKey: issueKey, jiraReviewers: users)
                            }
                        }
                        done(success)
                    }
                }
            },
            onCancel: { [weak self] in
                self?.userFieldWindow?.close()
                self?.userFieldWindow = nil
            }
        )
        presentDialog(view, title: "\(shortcut.label): \(issueKey)", size: NSSize(width: 520, height: 440), window: \.userFieldWindow)
    }

    private func presentCommentDialog(issueKey: String) {
        let view = CommentDialog(
            issueKey: issueKey,
            onSubmit: { [weak self] comment, done in
                self?.jiraClient.addComment(issueKey: issueKey, comment: comment) { success in
                    DispatchQueue.main.async {
                        if success {
                            self?.commentWindow?.close()
                            self?.commentWindow = nil
                            self?.refreshMenu()
                        }
                        done(success)
                    }
                }
            },
            onCancel: { [weak self] in
                self?.commentWindow?.close()
                self?.commentWindow = nil
            }
        )
        presentDialog(view, title: "Comment: \(issueKey)", size: NSSize(width: 520, height: 340), window: \.commentWindow)
    }

    private func presentTransitionDialog(
        issueKey: String,
        transitionId: String,
        transitionName: String,
        config: TransitionPromptConfig
    ) {
        let showMirror = config.hasUserField
            && shouldShowGithubMirrorCheckbox(forJiraFieldId: config.userFieldId)
        let prStatus = PRActionsStatus()
        if config.hasPRActions {
            populatePRActionsStatus(prStatus, issueKey: issueKey)
        } else {
            prStatus.loading = false
        }
        // Read which fields Jira requires for THIS transition only, and only now that a dialog is
        // actually opening. Deliberately not folded into the transitions call that builds the issue
        // submenu (`attachIssueSubmenu`): that one runs per issue on every menu rebuild.
        let requirements = TransitionFieldRequirements()
        if config.hasGatableField {
            jiraClient.getRequiredFieldIds(issueKey: issueKey, transitionId: transitionId) { ids in
                DispatchQueue.main.async { requirements.finish(ids) }
            }
        } else {
            requirements.finish([])
        }
        let view = TransitionDialog(
            issueKey: issueKey,
            transitionName: transitionName,
            config: config,
            showGithubMirrorCheckbox: showMirror,
            prStatus: prStatus,
            requirements: requirements,
            onSubmit: { [weak self] comment, users, freeText, selectValue, updateGithub, prActions, done in
                self?.submitTransition(
                    issueKey: issueKey,
                    transitionId: transitionId,
                    config: config,
                    comment: comment,
                    users: users,
                    freeText: freeText,
                    selectValue: selectValue,
                    updateGithub: updateGithub,
                    prActions: prActions,
                    prStatus: prStatus,
                    completion: done
                )
            },
            resolveThreadAuthors: { [weak self] url, done in
                guard let self else { return done([]) }
                let token = self.gitHubToken.trimmingCharacters(in: .whitespaces)
                guard !token.isEmpty else { return done([]) }
                GithubClient().fetchUnresolvedReviewThreads(url: url, token: token) { threads in
                    done((threads ?? []).map(\.author))
                }
            },
            onCancel: { [weak self] in
                self?.transitionWindow?.close()
                self?.transitionWindow = nil
            }
        )
        presentDialog(view, title: "Transition: \(transitionName)", size: NSSize(width: 520, height: 480), window: \.transitionWindow)
    }

    private func submitTransition(
        issueKey: String,
        transitionId: String,
        config: TransitionPromptConfig,
        comment: String,
        users: [JiraUser],
        freeText: String,
        selectValue: String,
        updateGithub: Bool,
        prActions: PRActionChoices,
        prStatus: PRActionsStatus,
        completion: @escaping (TransitionSubmitOutcome) -> Void
    ) {
        let updates = config.fieldUpdates(users: users, freeText: freeText, selectValue: selectValue)

        let effectiveComment = config.includeComment ? comment : nil
        // Pinned now, not read at completion time: the batch can outlive this dialog being replaced.
        let submittedFrom = transitionWindow

        jiraClient.transitionIssue(
            issueKey: issueKey,
            to: transitionId,
            comment: effectiveComment,
            fieldUpdates: updates
        ) { [weak self] result in
            DispatchQueue.main.async {
                if case .failed(let message, let fieldsWritten) = result {
                    // The fields go up as a PUT before the transition POST, so a refusal can leave
                    // them persisted — which is what `fieldsAlreadyWritten` reports. Those are the
                    // fields the menu groups and renders from, so a write that landed still needs
                    // the refresh even though the move did not happen.
                    if fieldsWritten { self?.refreshAfterWrite() }
                    // Jira refused, or was unreachable. The window stays up carrying the server's
                    // own words — a message like "Testers are required before moving into QA." is
                    // only useful where it can be read.
                    completion(.jiraRefused(
                        message: message ?? "Jira rejected the transition and gave no reason.",
                        fieldsWritten: fieldsWritten
                    ))
                    return
                }
                self?.refreshAfterWrite()
                if updateGithub, config.hasUserField {
                    self?.mirrorReviewersToGithub(issueKey: issueKey, jiraReviewers: users)
                }
                guard prActions.hasWork else {
                    self?.closeTransitionWindow(submittedFrom)
                    completion(.applied)
                    return
                }
                // The window deliberately stays open until the PR actions land. Closing here is
                // what used to make a failed review invisible: the ticket had moved, the window
                // had gone, and only a notification carried the bad news.
                self?.applyPRActions(issueKey: issueKey, actions: prActions, prStatus: prStatus) { tally in
                    switch tally.report {
                    case .clean:
                        self?.closeTransitionWindow(submittedFrom)
                        completion(.applied)
                    case .nothingRan(let reason):
                        completion(.prActionsDidNotRun(reason: reason))
                    case .failures(let lines):
                        completion(.prActionsIncomplete(lines: lines))
                    }
                }
            }
        }
    }

    /// Closes the transition window only if it is still the one that submitted. The window now
    /// stays up for the whole GitHub batch, so "submit A, reopen the menu, start B" is reachable —
    /// and A's completion must not close B's half-filled dialog.
    private func closeTransitionWindow(_ expected: NSWindow?) {
        guard let expected, transitionWindow === expected else { return }
        transitionWindow?.close()
        transitionWindow = nil
    }
    
    @objc
    func openSearchResults() {
        guard let encoded = jql.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseUrl)/issues?jql=" + encoded)
        else { return }
        NSWorkspace.shared.open(url)
    }

    @objc
    func openAllIssues() {
        let trimmed = allIssuesJQL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(baseUrl)/issues?jql=" + encoded)
        else { return }
        NSWorkspace.shared.open(url)
    }

    /// Turns a user-supplied URL preference into an openable URL.
    /// Accepts an absolute `http(s)://…` URL, or a path that's appended to the Jira base URL.
    /// Empty / whitespace-only input returns nil so the corresponding menu entry can be skipped.
    private func resolveExternalURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return URL(string: trimmed)
        }
        let path = trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
        return URL(string: baseUrl + path)
    }

    @objc
    func openDashboard(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL {
            NSWorkspace.shared.open(url)
        }
    }
    
    @objc
    func openCreateNewIssue() {
        guard let url = URL(string: "\(baseUrl)/secure/CreateIssue!default.jspa") else { return }
        NSWorkspace.shared.open(url)
    }

    @objc
    func openLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc
    func copyToClipboard(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        AppDelegate.putOnClipboard(text)
    }

    /// Copies a status group, in one of four shapes chosen by the modifier keys held at the click.
    ///
    /// The modifiers are read here rather than expressed as four `alternate` menu items: alternates
    /// would quadruple the rows in an already long menu, and AppKit only swaps them for a modifier
    /// set declared per item, so the four-way matrix needs all four present under every status.
    /// One item that reads the flags is the same behaviour at a quarter of the menu.
    ///
    /// `NSEvent.modifierFlags` is live keyboard state, not the state carried by the click, so a
    /// modifier released in the gap between mouse-up and this action running is not seen. The row is
    /// a plain `NSMenuItem`, which gets no event to read instead; the alternative is a custom
    /// `NSMenuItem.view` like `PRMenuItemView`, which does read `event.modifierFlags` in `mouseUp` —
    /// at the cost of not picking up standard menu row metrics or highlighting, the same trade
    /// `makeSectionHeader` declines. Judged not worth it for a gap a user has to race.
    @objc
    func copyStatusList(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? StatusCopyPayload else { return }
        AppDelegate.putOnClipboard(
            AppDelegate.statusCopyText(payload, modifiers: NSEvent.modifierFlags)
        )
    }

    /// The one place anything in the app writes the pasteboard.
    static func putOnClipboard(_ text: String, on pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The browser URL for a ticket. The only construction of it — `baseUrl` already resolves Cloud
    /// vs Server, so callers must not assemble their own.
    static func browseURL(forKey key: String, baseUrl: String) -> String {
        "\(baseUrl)/browse/\(key)"
    }
    
    @objc
    func openPrefecencesWindow(_: NSStatusBarButton?) {
        NSLog("Open preferences window")
        if preferencesWindow != nil {
            preferencesWindow.close()
        }
        // Size the window up-front to match PreferencesView's frame; otherwise the hosting view
        // resizes the window mid-layout and AppKit logs a layout-recursion warning.
        preferencesWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 950, height: 760),
            styleMask: [.closable, .titled],
            backing: .buffered,
            defer: false
        )
        // Keep the window alive across close so reopening doesn't fight a released window —
        // the previous default (isReleasedWhenClosed = true) was a source of CA-commit warnings
        // on the second open.
        preferencesWindow.isReleasedWhenClosed = false
        preferencesWindow.title = "Preferences"
        preferencesWindow.contentView = NSHostingView(rootView: PreferencesView())
        preferencesWindow.center()

        NSApplication.shared.activate(ignoringOtherApps: true)
        preferencesWindow.makeKeyAndOrderFront(nil)
    }
    
    @objc
    func openAboutWindow(_: NSStatusBarButton?) {
        NSLog("Open about window")
        if aboutWindow != nil {
            aboutWindow.close()
        }
        aboutWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 340),
            styleMask: [.closable, .titled],
            backing: .buffered,
            defer: false
        )
        aboutWindow.isReleasedWhenClosed = false
        aboutWindow.title = "About"
        aboutWindow.contentView = NSHostingView(rootView: AboutView())
        aboutWindow.center()

        NSApplication.shared.activate(ignoringOtherApps: true)
        aboutWindow.makeKeyAndOrderFront(nil)
    }
    
    /// The linked-ticket rows for a ticket's submenu: its epic (or a sub-task's parent), then one row
    /// per issue link in Jira's order. Titles like "Epic: ABC-1" or "Blocked by: ABC-2".
    static func linkedTicketRows(for issue: Issue) -> [(title: String, key: String, role: LinkedRowRole)] {
        var rows: [(title: String, key: String, role: LinkedRowRole)] = []
        if let parent = issue.fields.parent {
            let isEpic = parent.fields?.issuetype?.name == "Epic"
            rows.append(("\(isEpic ? "Epic" : "Parent"): \(parent.key)", parent.key, isEpic ? .epic : .plain))
        }
        for link in issue.fields.issuelinks ?? [] {
            let other: LinkedIssue
            let phrase: String?
            if let inward = link.inwardIssue {
                other = inward
                phrase = link.type.inward
            } else if let outward = link.outwardIssue {
                other = outward
                phrase = link.type.outward
            } else {
                continue
            }
            let label = linkLabel(phrase ?? "linked")
            let role: LinkedRowRole = label == "Blocks" || label == "Blocked by" ? .blocker : .plain
            rows.append(("\(label): \(other.key)", other.key, role))
        }
        return rows
    }

    enum LinkedRowRole { case epic, blocker, plain }

    /// Blockers take the Bug red and an epic the Epic purple, so both read the same as on ticket rows.
    static func linkedRowColor(_ role: LinkedRowRole) -> NSColor? {
        switch role {
        case .epic: return issueTypeColor("Epic")
        case .blocker: return issueTypeRed
        case .plain: return nil
        }
    }

    /// Only the words before the key take the colour; the key keeps the normal menu text colour.
    static func linkedRowTitle(_ title: String, key: String, labelColor: NSColor) -> NSAttributedString {
        let attr = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        let labelLength = (title as NSString).length - (key as NSString).length
        attr.addAttribute(.foregroundColor, value: labelColor, range: NSRange(location: 0, length: labelLength))
        return attr
    }

    /// "is blocked by" -> "Blocked by", "blocks" -> "Blocks", "relates to" -> "Relates to".
    static func linkLabel(_ phrase: String) -> String {
        var words = phrase.trimmingCharacters(in: .whitespaces)
        if words.lowercased().hasPrefix("is ") {
            words = String(words.dropFirst(3))
        }
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// Builds a git-safe branch name like `PROJ-1234-fix-flaky-login`. Title is lowercased,
    /// non-alphanumerics become hyphens, runs collapse, leading/trailing hyphens stripped,
    /// title slug is capped so the full branch stays under ~60 chars.
    static func branchName(forKey key: String, title: String, maxSlugLength: Int = 50) -> String {
        var chars: [Character] = []
        for ch in title.lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                chars.append(ch)
            } else {
                chars.append("-")
            }
        }
        var slug = String(chars)
        while slug.contains("--") {
            slug = slug.replacingOccurrences(of: "--", with: "-")
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > maxSlugLength {
            slug = String(slug.prefix(maxSlugLength))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        return slug.isEmpty ? key : "\(key)-\(slug)"
    }

    /// True when the mirror-to-GitHub checkbox should appear for a dialog editing this Jira
    /// field. Requires: the field is the configured "PR reviewer" Jira field, a GitHub token,
    /// and a mapping file path — the mirror can't do anything useful without all three.
    private func shouldShowGithubMirrorCheckbox(forJiraFieldId fieldId: String) -> Bool {
        let target = self.githubPRReviewerJiraFieldId.trimmingCharacters(in: .whitespaces)
        let candidate = fieldId.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, target == candidate else { return false }
        guard !self.gitHubToken.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard !self.jiraGithubUserMapPath.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return true
    }

    /// Mirrors the Jira reviewer picker onto the linked GitHub PR(s): adds me (looked up in
    /// the mapping file via my own Jira accountId) to the PR assignees, and adds the selected
    /// Jira users as requested reviewers. Fire-and-forget with a notification summary — the
    /// Jira update has already committed by the time this runs, so we degrade gracefully on
    /// any failure. Only touches OPEN PRs on github.com.
    private func mirrorReviewersToGithub(issueKey: String, jiraReviewers: [JiraUser]) {
        let token = self.gitHubToken.trimmingCharacters(in: .whitespaces)
        let mapPath = self.jiraGithubUserMapPath.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty,
              let map = JiraGithubUserMap.load(fromPath: mapPath, bookmark: self.jiraGithubUserMapBookmark)
        else {
            sendNotification(body: "GitHub PR update skipped for \(issueKey): mapping file not loaded.")
            return
        }

        let reviewerLogins: [String] = jiraReviewers.compactMap { user in
            guard let accountId = user.accountId, !accountId.isEmpty else { return nil }
            return map.githubLogin(forJiraAccountId: accountId)
        }
        let unmappedReviewers = jiraReviewers.filter { user in
            guard let accountId = user.accountId, !accountId.isEmpty else { return true }
            return map.githubLogin(forJiraAccountId: accountId) == nil
        }

        // Resolve "me" via my own Jira accountId → GitHub login (same map).
        jiraClient.getCurrentUser { [weak self] me in
            guard let self else { return }
            let myGithub: String? = {
                guard let accountId = me?.accountId, !accountId.isEmpty else { return nil }
                return map.githubLogin(forJiraAccountId: accountId)
            }()

            self.jiraClient.getIssueId(byKey: issueKey) { issueId in
                guard let issueId else {
                    sendNotification(body: "GitHub PR update skipped: could not look up \(issueKey).")
                    return
                }
                self.jiraClient.getIssuePullRequests(issueId: issueId) { prs in
                    self.prsWithGithubFallback(prs, issueKey: issueKey) { merged in
                        let openGithubPRs = merged.filter {
                            $0.status.uppercased() == "OPEN" && $0.url.contains("github.com")
                        }
                        guard !openGithubPRs.isEmpty else {
                            sendNotification(body: "GitHub PR update skipped: no open PR linked to \(issueKey).")
                            return
                        }
                        self.applyGithubMirror(
                            prs: openGithubPRs,
                            myGithubLogin: myGithub,
                            desiredReviewerLogins: reviewerLogins,
                            knownGithubLogins: map.knownGithubLogins,
                            unmappedReviewerNames: unmappedReviewers.map(\.displayName),
                            token: token,
                            issueKey: issueKey
                        )
                    }
                }
            }
        }
    }

    /// Second half of the mirror flow — syncs each open PR to match the Jira reviewer set.
    /// Reviewers already on the PR that aren't in the mapping file are left alone so
    /// external contributors aren't accidentally removed. Posts one summary notification.
    private func applyGithubMirror(
        prs: [JiraPullRequest],
        myGithubLogin: String?,
        desiredReviewerLogins: [String],
        knownGithubLogins: Set<String>,
        unmappedReviewerNames: [String],
        token: String,
        issueKey: String
    ) {
        let client = GithubClient()
        let group = DispatchGroup()
        let syncQueue = DispatchQueue(label: "githubMirror.sync")
        var assignFailures = 0
        var addFailures = 0
        var removeFailures = 0
        // Reviewer changes are per-PR (they depend on that PR's current state), so use max
        // (union of add+remove attempts) rather than assuming every PR has both.
        var reviewerAttempted = 0
        // PRs whose current reviewer list couldn't be read — sync is skipped for those
        // entirely, because diffing against an unknown state would remove people on any
        // auth/network failure.
        var reviewerFetchFailures = 0

        // Case-fold both sides — GitHub API comparisons are case-insensitive on logins.
        let desiredSet = Set(desiredReviewerLogins.map { $0.lowercased() })

        for pr in prs {
            if let me = myGithubLogin {
                group.enter()
                client.addPRAssignees(url: pr.url, assignees: [me], token: token) { ok in
                    syncQueue.async {
                        if !ok { assignFailures += 1 }
                        group.leave()
                    }
                }
            }

            group.enter()
            client.getPRRequestedReviewers(url: pr.url, token: token) { current in
                guard let current else {
                    syncQueue.async {
                        reviewerFetchFailures += 1
                        group.leave()
                    }
                    return
                }
                let currentSet = Set(current.map { $0.lowercased() })
                // Add anyone in the ticket's list who isn't already requested on the PR.
                let toAdd = desiredReviewerLogins.filter { !currentSet.contains($0.lowercased()) }
                // Remove anyone requested on the PR who's in our mapping (i.e. "ours to touch")
                // but isn't on the ticket right now. Anyone outside the map stays.
                let toRemove = current.filter { login in
                    let lc = login.lowercased()
                    return knownGithubLogins.contains(lc) && !desiredSet.contains(lc)
                }

                var didAttempt = false

                if !toAdd.isEmpty {
                    didAttempt = true
                    group.enter()
                    client.requestPRReviewers(url: pr.url, reviewers: toAdd, token: token) { ok in
                        syncQueue.async {
                            if !ok { addFailures += 1 }
                            group.leave()
                        }
                    }
                }
                if !toRemove.isEmpty {
                    didAttempt = true
                    group.enter()
                    client.removePRReviewers(url: pr.url, reviewers: toRemove, token: token) { ok in
                        syncQueue.async {
                            if !ok { removeFailures += 1 }
                            group.leave()
                        }
                    }
                }

                syncQueue.async {
                    if didAttempt { reviewerAttempted += 1 }
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            var parts: [String] = []
            if myGithubLogin != nil {
                let ok = prs.count - assignFailures
                parts.append("assigned \(ok)/\(prs.count)")
            } else {
                parts.append("no GitHub login for you in map — assignee skipped")
            }
            if reviewerAttempted > 0 {
                let failures = addFailures + removeFailures
                parts.append("reviewers synced on \(reviewerAttempted - min(failures, reviewerAttempted))/\(reviewerAttempted)")
            } else if !prs.isEmpty && reviewerFetchFailures == 0 {
                parts.append("reviewers already in sync")
            }
            if reviewerFetchFailures > 0 {
                parts.append("couldn't read reviewers on \(reviewerFetchFailures) PR\(reviewerFetchFailures == 1 ? "" : "s") — sync skipped")
            }
            if !unmappedReviewerNames.isEmpty {
                parts.append("unmapped: \(unmappedReviewerNames.joined(separator: ", "))")
            }
            sendNotification(body: "GitHub PR update for \(issueKey): \(parts.joined(separator: "; ")).")
        }
    }

    /// Populates the transition dialog's PR-actions status view-model: resolves the ticket's
    /// linked open GitHub PRs, enriches each via GraphQL (approval state, current assignees,
    /// repo merge-methods), and reports whether the Jira ticket's assignee is the current user.
    /// All updates land on the main thread since `PRActionsStatus` drives SwiftUI.
    /// `completion` fires once, on the main queue, when the GitHub side has settled — which is what the
    /// bulk batch sequences on. The Jira assignee/display fetch above is deliberately not awaited: it
    /// only fills view-model fields, and `applyPRActions` re-reads the assignee itself.
    private func populatePRActionsStatus(
        _ status: PRActionsStatus,
        issueKey: String,
        completion: @escaping () -> Void = {}
    ) {
        let token = self.gitHubToken.trimmingCharacters(in: .whitespaces)

        // Jira side: assignee display + is-me check. Independent of GitHub, fires in parallel.
        // A failed read (nil) renders the same as unassigned — display-only here.
        jiraClient.getIssueFieldUsers(issueKey: issueKey, fieldId: "assignee") { [weak self] assignees in
            guard let self else { return }
            let assignee = assignees?.first
            self.jiraClient.getCurrentUser { me in
                DispatchQueue.main.async {
                    status.jiraAssigneeName = assignee?.displayName
                    status.jiraAssignedToMe = assignee?.isSame(as: me) ?? false
                }
            }
        }

        // GitHub side: linked PRs + enrichment. Everything below no-ops without a token.
        jiraClient.getIssueId(byKey: issueKey) { [weak self] issueId in
            // A deallocated delegate must still release a batch that is waiting on this.
            guard let self else {
                DispatchQueue.main.async { completion() }
                return
            }
            guard let issueId else {
                DispatchQueue.main.async {
                    status.lookupFailed = true
                    status.loading = false
                    completion()
                }
                return
            }
            self.jiraClient.getIssuePullRequests(issueId: issueId) { prs in
                self.prsWithGithubFallback(prs, issueKey: issueKey) { merged in
                    let openGithub = merged.filter(PRActionsStatus.isActionable)
                    guard !token.isEmpty, !openGithub.isEmpty else {
                        DispatchQueue.main.async {
                            status.openPRs = []
                            status.loading = false
                            completion()
                        }
                        return
                    }
                    let group = DispatchGroup()
                    let syncQueue = DispatchQueue(label: "prActions.status")
                    var results: [String: PRActionsStatus.LinkedPR] = [:]
                    let client = GithubClient()
                    for pr in openGithub {
                        group.enter()
                        client.fetchPRStatus(url: pr.url, token: token) { gh in
                            let entry = PRActionsStatus.LinkedPR(
                                url: pr.url,
                                label: "\(pr.repoSlug) #\(pr.numberOnly)",
                                isMerged: gh?.isMerged ?? false,
                                viewerApproved: gh?.viewerLatestReviewState == "APPROVED",
                                viewerRequestedChanges: gh?.viewerLatestReviewState == "CHANGES_REQUESTED",
                                isDraft: gh?.isDraft ?? false,
                                unresolvedThreads: gh?.unresolvedThreads,
                                mergeStateStatus: gh?.mergeStateStatus,
                                statesKnown: gh != nil,
                                assignees: gh?.assignees ?? [],
                                mergeCommitAllowed: gh?.mergeCommitAllowed ?? false,
                                squashMergeAllowed: gh?.squashMergeAllowed ?? false,
                                rebaseMergeAllowed: gh?.rebaseMergeAllowed ?? false,
                                reviews: gh?.reviews
                            )
                            syncQueue.async {
                                results[pr.url] = entry
                                group.leave()
                            }
                        }
                    }
                    group.notify(queue: .main) {
                        status.openPRs = openGithub.compactMap { results[$0.url] }
                        status.loading = false
                        completion()
                    }
                }
            }
        }
    }

    /// Runs a batch's PR actions, ticket by ticket. See `applyPRActionsForBatch`.
    /// Runs the PR actions for a batch of tickets, one ticket at a time, through the same
    /// `applyPRActions` the single-issue path uses.
    ///
    /// Sequential by ticket on purpose. A bulk move across several tickets in one repository is exactly
    /// the shape GitHub's secondary rate limit targets — concurrent writes to a single repo — and the
    /// failure it produces is a 403 that reads as "the action didn't happen", which is what this whole
    /// area exists to stop. Ordering *within* a ticket (resolve before merge) is unchanged because it
    /// lives inside `applyPRActions`; this introduces no second ordering.
    private func applyPRActionsForBatch(
        issueKeys: [String],
        actions: PRActionChoices,
        completion: @escaping ([(key: String, tally: PRActionTally)]) -> Void
    ) {
        var results: [(key: String, tally: PRActionTally)] = []
        var remaining = issueKeys

        func next() {
            guard !remaining.isEmpty else {
                completion(results)
                return
            }
            let key = remaining.removeFirst()
            let status = PRActionsStatus()
            // Reuses the single path's enrichment, so the two cannot disagree about a PR's state.
            populatePRActionsStatus(status, issueKey: key) { [weak self] in
                guard let self else {
                    completion(results)
                    return
                }
                // Seeded per ticket, with the same rules the single dialog seeds by: a PR already
                // approved is skipped when the blanket action is request-changes, and one whose review
                // state could not be read is skipped rather than acted on blind. Without this the batch
                // would resolve every PR to the blanket action and supersede his own approvals.
                var seeded = actions
                seeded.reviewByPRURL = PRActionsStatus.seedActions(
                    blanket: actions.review, prs: status.openPRs
                )
                self.applyPRActions(
                    issueKey: key, actions: seeded, prStatus: status, notify: false
                ) { tally in
                    results.append((key: key, tally: tally))
                    next()
                }
            }
        }
        next()
    }

    /// How many keys a notification names before it starts counting instead.
    private static let namedIssueKeyLimit = 3

    /// Names the issues an action covered, collapsing a long list so a banner stays readable.
    ///
    /// macOS clips a notification body, and a clipped run of keys loses both the keys it cuts and
    /// any sense of how many there were — so past the limit this trades the tail for an explicit
    /// count.
    ///
    /// Sorted naturally rather than lexicographically: the caller's keys come out of a `Set`, so
    /// some order has to be imposed or the same batch names a different three tickets each run —
    /// and a plain string sort puts DEV-10 and DEV-11 ahead of DEV-2, which makes the three keys on
    /// show look arbitrary to anyone reading their own ticket numbers.
    static func issueKeyList(_ keys: [String]) -> String {
        let sorted = keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard sorted.count > namedIssueKeyLimit else { return sorted.joined(separator: ", ") }
        return sorted.prefix(namedIssueKeyLimit).joined(separator: ", ")
            + " +\(sorted.count - namedIssueKeyLimit) more"
    }

    /// One line per ticket that had something to report, plus the Jira-side failures. Built from the same
    /// tallies the single path renders, so a batch cannot describe an action differently.
    static func bulkPRActionsSummary(
        movedKeys: [String],
        jiraFailures: [(key: String, reason: String?)],
        prResults: [(key: String, tally: PRActionTally)]
    ) -> String {
        var problems: [String] = []
        for failure in jiraFailures {
            if let reason = failure.reason {
                problems.append("\(failure.key) not moved: \(reason)")
            } else {
                problems.append("\(failure.key) not moved")
            }
        }
        for result in prResults {
            switch result.tally.report {
            case .clean:
                continue
            case .nothingRan(let reason):
                problems.append("\(result.key): \(reason)")
            case .failures(let failureLines):
                for line in failureLines {
                    problems.append("\(result.key): \(line)")
                }
            }
        }
        let moved = movedKeys.count
        let moveLine = moved == 0
            ? "Moved no issues"
            : "Moved \(moved) issue\(moved == 1 ? "" : "s") (\(AppDelegate.issueKeyList(movedKeys)))"
        guard !problems.isEmpty else { return moveLine }
        // The count of problems leads because a banner truncates: whatever survives the clip should say
        // that something went wrong and how much of it, rather than opening with what succeeded.
        return (["\(problems.count) PROBLEM\(problems.count == 1 ? "" : "S") — \(moveLine):"] + problems)
            .joined(separator: "\n")
    }

    private func applyPRActions(
        issueKey: String,
        actions: PRActionChoices,
        prStatus: PRActionsStatus,
        notify: Bool = true,
        completion: @escaping (PRActionTally) -> Void
    ) {
        let token = self.gitHubToken.trimmingCharacters(in: .whitespaces)
        guard !token.isEmpty else {
            if notify { sendNotification(body: "PR actions skipped for \(issueKey): no GitHub token set.") }
            completion(PRActionTally(blockedReason: "No GitHub token is set, so no PR action ran."))
            return
        }
        let candidates = prStatus.openPRs.filter { !$0.isMerged }
        guard !prStatus.lookupFailed else {
            // Empty because the lookup failed is not empty because there is nothing there. The single
            // dialog blocks submit on this; a batch has already moved the ticket, so it reports instead.
            let reason = "Couldn't look up this ticket's linked PRs, so no PR action ran."
            if notify { sendNotification(body: "PR actions for \(issueKey): \(reason)") }
            completion(PRActionTally(blockedReason: reason))
            return
        }
        guard !candidates.isEmpty else {
            if notify { sendNotification(body: "PR actions skipped for \(issueKey): no open linked PRs.") }
            completion(PRActionTally(blockedReason: "No open linked PRs were found, so no PR action ran."))
            return
        }

        let client = GithubClient()
        let group = DispatchGroup()
        // Every mutation of `tally` goes through this queue, and the final read is a `sync`
        // barrier on it — otherwise the skip counters, which no dispatch group waits on, can
        // still be in flight when the summary is built.
        let syncQueue = DispatchQueue(label: "prActions.apply")
        var tally = PRActionTally()
        // The denominator for the review summary: every candidate except the ones where the
        // review would add nothing. Empty when no review is going out at all, including the
        // blank-mandatory-comment case `reviewEvent` withholds.
        let plan = PRActionsStatus.reviewPlan(candidates: candidates, actions: actions)

        // Assignee sync needs the mapped GitHub login of the Jira assignee. Look it up once and
        // reuse across all PRs.
        let mapPath = self.jiraGithubUserMapPath.trimmingCharacters(in: .whitespaces)
        let map = JiraGithubUserMap.load(fromPath: mapPath, bookmark: self.jiraGithubUserMapBookmark)

        for planned in plan.submit {
            group.enter()
            client.submitPRReview(
                url: planned.pr.url, event: planned.event, body: actions.trimmedReviewComment, token: token
            ) { ok in
                syncQueue.async {
                    if ok { tally.reviewOK += 1 } else { tally.reviewFailed.append(planned.pr.label) }
                    group.leave()
                }
            }
        }

        // Resolution shares the first phase with reviews, which is what puts it before any merge: the
        // barrier below is the only thing separating the two, and a branch requiring conversation
        // resolution refuses a merge outright rather than queueing behind it.
        if actions.resolveThreads {
            for pr in candidates {
                group.enter()
                client.fetchUnresolvedReviewThreads(url: pr.url, token: token) { threads in
                    guard let threads else {
                        syncQueue.async {
                            // total 0 means the read itself failed, which is a different sentence from
                            // "we tried and some didn't take".
                            tally.resolveFailed.append((label: pr.label, closed: 0, total: 0))
                            group.leave()
                        }
                        return
                    }
                    guard !threads.isEmpty else {
                        group.leave()
                        return
                    }
                    // Sequential, not concurrent: GitHub's secondary rate limit targets parallel writes
                    // to one repository, and a 403 here lands as "conversations not resolved" followed by
                    // the merge failing for exactly the reason this feature removes.
                    var closed: [String] = []
                    var anyFailed = false
                    var remaining = threads
                    func resolveNext() {
                        guard let thread = remaining.popLast() else {
                            syncQueue.async {
                                if !closed.isEmpty {
                                    tally.resolved.append((label: pr.label, authors: closed))
                                }
                                if anyFailed {
                                    tally.resolveFailed.append(
                                        (label: pr.label, closed: closed.count, total: threads.count)
                                    )
                                }
                                group.leave()
                            }
                            return
                        }
                        client.resolveReviewThread(id: thread.id, token: token) { ok in
                            if ok { closed.append(thread.author) } else { anyFailed = true }
                            resolveNext()
                        }
                    }
                    resolveNext()
                }
            }
        }

        // Reviews go out first; assignee sync + merges follow so they don't race a stale
        // "you haven't approved" merge-eligibility check on the GitHub side.
        group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
            let secondPassGroup = DispatchGroup()

            // Look up the Jira Assignee once (fresh — avoids a stale prStatus snapshot) and
            // reuse the mapped GitHub login across all eligible PRs.
            secondPassGroup.enter()
            self.jiraClient.getIssueFieldUsers(issueKey: issueKey, fieldId: "assignee") { assignees in
                if assignees == nil && actions.syncAssignee {
                    // Couldn't read the Jira assignee — sync degrades to a no-op, but the
                    // summary must say so rather than claim "already assigned".
                    syncQueue.async { tally.assigneeLookupFailed = true }
                }
                let mappedLogin: String? = {
                    guard actions.syncAssignee,
                          let map,
                          let accountId = assignees?.first?.accountId,
                          !accountId.isEmpty
                    else { return nil }
                    return map.githubLogin(forJiraAccountId: accountId)
                }()

                for pr in candidates {
                    if actions.syncAssignee {
                        if pr.assignees.isEmpty, let me = mappedLogin {
                            secondPassGroup.enter()
                            client.addPRAssignees(url: pr.url, assignees: [me], token: token) { ok in
                                syncQueue.async {
                                    if ok { tally.assignSet += 1 } else { tally.assignFailed.append(pr.label) }
                                    secondPassGroup.leave()
                                }
                            }
                        } else {
                            // Already assigned, or no login could be resolved for the
                            // Jira Assignee — nothing attempted.
                            syncQueue.async { tally.assignNotTouched += 1 }
                        }
                    }

                    if actions.merge {
                        if prStatus.allowsMergeMethod(actions.mergeMethod, on: pr) {
                            secondPassGroup.enter()
                            client.mergePR(url: pr.url, method: actions.mergeMethod, token: token) { ok in
                                guard !ok else {
                                    syncQueue.async {
                                        tally.mergeOK += 1
                                        secondPassGroup.leave()
                                    }
                                    return
                                }
                                // Re-read rather than reuse the dialog's snapshot: resolution may have
                                // just changed the very count that would be reported.
                                client.fetchPRStatus(url: pr.url, token: token) { fresh in
                                    let reason = GithubClient.mergeBlockReason(
                                        mergeStateStatus: fresh?.mergeStateStatus,
                                        unresolvedThreads: fresh?.unresolvedThreads ?? 0
                                    )
                                    syncQueue.async {
                                        tally.mergeFailed.append((label: pr.label, reason: reason))
                                        secondPassGroup.leave()
                                    }
                                }
                            }
                        } else {
                            syncQueue.async { tally.mergeSkipped += 1 }
                        }
                    }
                }
                secondPassGroup.leave()
            }

            secondPassGroup.notify(queue: .main) {
                // Barrier read: drains every pending mutation before anything reports.
                let final = syncQueue.sync { tally }
                if notify { sendNotification(body: AppDelegate.prActionsSummaryBody(
                    issueKey: issueKey,
                    actions: actions,
                    candidateCount: candidates.count,
                    plan: plan,
                    tally: final
                )) }
                completion(final)
            }
        }
    }

    /// What one `applyPRActions` batch actually did. Split out from the notification text so the
    /// wording — in particular that a failure never reads like a skip — is testable without a
    /// network round trip.
    struct PRActionTally {
        var reviewOK = 0
        var mergeOK = 0, mergeSkipped = 0
        var assignSet = 0, assignNotTouched = 0
        var assigneeLookupFailed = false
        /// Labels ("owner/repo #12") of the PRs each action was attempted on and failed. Labels
        /// rather than counts because the dialog has to name which PR of the three didn't take.
        var reviewFailed: [String] = []
        /// Merge failures with the blocker GitHub named, so the window can say why rather than only that.
        var mergeFailed: [(label: String, reason: String?)] = []
        var assignFailed: [String] = []
        /// Conversations resolved, per PR, with the authors whose threads were closed. Attribution is the
        /// point: resolving someone else's unanswered question should not read as a bare count.
        var resolved: [(label: String, authors: [String])] = []
        /// A PR where resolution stopped short, with how many threads it had and how many closed before
        /// it did. Partial success must not read as either total failure or total success.
        var resolveFailed: [(label: String, closed: Int, total: Int)] = []
        /// Set when the batch never started — no token, no open PRs. Not a failure of an action;
        /// the dialog reports it as a reason nothing ran.
        var blockedReason: String?

        var reviewFail: Int { reviewFailed.count }
        var mergeFail: Int { mergeFailed.count }
        var assignFail: Int { assignFailed.count }
        var resolveFail: Int { resolveFailed.count }

        /// Actions that were attempted against GitHub and came back refused or unreachable.
        /// Deliberately excludes the skip counters: not attempting something is not failing at it.
        var failureCount: Int { reviewFail + mergeFail + assignFail + resolveFail }

        /// One line per failed action, naming the PR. This is what the dialog lists, so the
        /// partial case — three linked PRs, the second one fails — points at the right PR.
        var failureLines: [String] {
            reviewFailed.map { "Review not submitted on \($0)" }
                + mergeFailed.map { failure in
                    guard let reason = failure.reason else { return "Merge failed on \(failure.label)" }
                    return "Merge failed on \(failure.label): \(reason)"
                }
                + resolveFailed.map { failure in
                    guard failure.total > 0 else {
                        return "Couldn't read the conversations on \(failure.label)"
                    }
                    guard failure.closed > 0 else {
                        return "Resolved 0 of \(failure.total) conversations on \(failure.label)"
                    }
                    return "Resolved only \(failure.closed) of \(failure.total) conversations on \(failure.label)"
                }
                + assignFailed.map { "Assignee not set on \($0)" }
        }

        /// How this batch should be reported. A pure function so the distinction that matters —
        /// "nothing ran" is not "something failed" — is decided in one tested place rather than by
        /// whoever assembles the strings.
        enum Report: Equatable {
            /// Everything asked for landed.
            case clean
            /// The batch never started. Worth saying, but it is not a failure.
            case nothingRan(reason: String)
            /// Actions were attempted and did not land, one line each.
            case failures([String])
        }

        var report: Report {
            if let blockedReason { return .nothingRan(reason: blockedReason) }
            let lines = failureLines
            return lines.isEmpty ? .clean : .failures(lines)
        }
    }

    /// The body of the one summary notification a PR-actions batch posts.
    ///
    /// Leads with the failure count when anything failed. This runs only after the Jira transition
    /// has already succeeded, so a failed action means the ticket moved and GitHub did not follow —
    /// and every client's error path otherwise only `print`s, making this notification the sole
    /// place that shows up. Banners truncate, so the failure can't trail behind a success ratio.
    static func prActionsSummaryBody(
        issueKey: String,
        actions: PRActionChoices,
        candidateCount: Int,
        plan: PRActionsStatus.ReviewPlan,
        tally: PRActionTally
    ) -> String {
        var parts: [String] = []
        if !plan.withheldForBlankComment.isEmpty {
            parts.append("request changes skipped: a comment is required")
        }
        // One clause per verb: per-PR overrides mean a batch is no longer one verb applied N times, and
        // reporting a REQUEST_CHANGES under "approved" would misstate what went out.
        for event in plan.submittedEvents {
            let attempted = plan.submitCount(for: event)
            let verb = event == "REQUEST_CHANGES" ? "requested changes on" : "approved"
            let ok = plan.submittedEvents.count == 1 ? tally.reviewOK : attempted - tally.reviewFail
            parts.append("\(verb) \(max(ok, 0))/\(attempted)")
        }
        if tally.reviewFail > 0 { parts.append("\(tally.reviewFail) review failed") }
        if !plan.alreadyApproved.isEmpty { parts.append("\(plan.alreadyApproved.count) already approved") }
        if !plan.stateUnknown.isEmpty {
            parts.append("\(plan.stateUnknown.count) skipped: review state unreadable")
        }
        if !plan.skippedByChoice.isEmpty { parts.append("\(plan.skippedByChoice.count) skipped") }
        if actions.resolveThreads {
            for entry in tally.resolved {
                let who = Array(Set(entry.authors)).sorted().joined(separator: ", ")
                let n = entry.authors.count
                parts.append("resolved \(n) conversation\(n == 1 ? "" : "s") on \(entry.label) (\(who))")
            }
            if tally.resolveFail > 0 { parts.append("\(tally.resolveFail) resolve failed") }
            if tally.resolved.isEmpty && tally.resolveFail == 0 {
                parts.append("no conversations to resolve")
            }
        }
        if actions.merge {
            let mergeAttempted = candidateCount - tally.mergeSkipped
            if mergeAttempted > 0 {
                parts.append("merged \(tally.mergeOK)/\(mergeAttempted) via \(actions.mergeMethod)")
                if tally.mergeFail > 0 { parts.append("\(tally.mergeFail) merge failed") }
            }
            if tally.mergeSkipped > 0 { parts.append("\(tally.mergeSkipped) skipped (method not allowed)") }
        }
        if actions.syncAssignee {
            parts.append("assignee set on \(tally.assignSet) PR\(tally.assignSet == 1 ? "" : "s")")
            if tally.assignFail > 0 { parts.append("\(tally.assignFail) assignee failed") }
            if tally.assignNotTouched > 0 {
                parts.append("\(tally.assignNotTouched) already assigned or unmapped")
            }
            if tally.assigneeLookupFailed { parts.append("Jira assignee lookup failed") }
        }
        let summary = parts.isEmpty ? "no changes" : parts.joined(separator: "; ")
        guard tally.failureCount > 0 else {
            return "PR actions for \(issueKey): \(summary)."
        }
        return "PR actions for \(issueKey): \(tally.failureCount) FAILED — "
            + "ticket moved, GitHub did not. \(summary)."
    }

    /// Accumulates the transition names seen on real tickets, so Preferences can warn about a prompt
    /// configured with a name that will never match. Union, case-insensitive, capped — a workflow has
    /// tens of transitions, not thousands, and an unbounded list in UserDefaults is its own bug.
    static func rememberTransitionNames(_ names: [String]) {
        guard !names.isEmpty else { return }
        let existing = Defaults[.seenTransitionNames]
        let merged = mergedTransitionNames(existing: existing, adding: names)
        if merged != existing {
            Defaults[.seenTransitionNames] = merged
        }
    }

    /// Pure half, so the merge rules are testable: trimmed, blanks dropped, first spelling of a name
    /// wins, sorted for a stable stored value, capped at 200.
    static func mergedTransitionNames(existing: [String], adding: [String]) -> [String] {
        var byFolded: [String: String] = [:]
        for name in existing + adding {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let folded = trimmed.lowercased()
            if byFolded[folded] == nil { byFolded[folded] = trimmed }
        }
        return Array(byFolded.values.sorted().prefix(200))
    }

    /// Generic Jira issue-key pattern (e.g. ABC-123). Deliberately not tied to any specific
    /// project keys — configs are user-supplied, nothing org-specific lives in source. Matched
    /// case-sensitively, mirroring how Jira's own integrations link branches/titles to tickets.
    private static let issueKeyRegex = try! NSRegularExpression(pattern: #"\b[A-Z][A-Z0-9]+-[0-9]+\b"#)

    /// Whether a key Jira gave us belongs to a highlighted project. Used where the string is known to
    /// be an issue key already — a ticket row's own key, and the dialogs opened from one.
    ///
    /// Nothing configured means every project qualifies, and it answers `true` without consulting a
    /// pattern at all. Running the generic one here would re-decide whether this is a key, which it is
    /// not our place to doubt: Jira DC lets an admin set the project-key pattern, so a perfectly valid
    /// `X-1` would come back grey. Only once the user names projects is there a question to ask.
    ///
    /// Whole-string when there is: the element holds a bare key, and a partial match would colour a key
    /// the filter exists to exclude.
    static func isHighlightedKey(_ key: String) -> Bool {
        guard !highlightedProjects(from: Defaults[.highlightedProjectKeys]).isEmpty else { return true }
        let range = NSRange(key.startIndex..., in: key)
        guard let match = issueKeyColorRegex.firstMatch(in: key, options: [], range: range) else {
            return false
        }
        return match.range == range
    }

    /// The configured project keys, parsed from the comma-separated setting: trimmed, empties dropped.
    static func highlightedProjects(from setting: String) -> [String] {
        setting.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Which strings get *colored*. Deliberately not `issueKeyRegex`: whether a PR is tied to a ticket
    /// is a different question, and keeping that on the generic pattern means narrowing what turns blue
    /// cannot push rows into "PRs Without Tickets".
    ///
    /// With no configured projects this is the generic pattern, so an unconfigured install colors keys
    /// in free text exactly as it did before the setting existed. With projects configured it matches
    /// only those, case-insensitively, and accepts any run of letters and digits after the dash — a key
    /// like ABC-XDFD2453 counts, and so does abc-1717.
    ///
    /// The trailing `(?!-)` makes a second dash kill the match rather than shorten it. Without it,
    /// `ABC-dfs-3js` would color `ABC-dfs`: there is a word boundary between `s` and `-`, so `\b` alone
    /// is happy to stop there. Backtracking cannot rescue it either, because the suffix has no other
    /// position where a boundary falls — which is what makes the whole match fail, as intended.
    ///
    /// That cuts both ways, and it is the deliberate cost of the rule: a branch-shaped title like
    /// `ABC-1717-fix-the-thing` colors nothing once a filter is on, where an unconfigured install would
    /// color `ABC-1717`. Nothing distinguishes it from `ABC-dfs-3js` without treating an all-digit
    /// suffix as special. Titles this app produces are `[ABC-1717] Summary`, which is unaffected.
    static func makeIssueKeyColorRegex(projects: [String]) -> NSRegularExpression {
        guard !projects.isEmpty else { return issueKeyRegex }
        let alternation = projects.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        // Escaped input should always compile. If it somehow doesn't, colour nothing — falling back to
        // the generic pattern would colour *every* project, the opposite of what the user asked for,
        // and silently. Nothing turning blue is at least visible.
        return (try? NSRegularExpression(
            pattern: #"\b(?:\#(alternation))-[A-Za-z0-9]+\b(?!-)"#,
            options: [.caseInsensitive]
        )) ?? matchNothingRegex
    }

    /// Never matches. `(?!)` is an empty negative lookahead, which fails wherever it is tried.
    private static let matchNothingRegex = try! NSRegularExpression(pattern: #"(?!)"#)

    /// `makeIssueKeyColorRegex` for the current setting, rebuilt only when the setting changes.
    /// Menu building calls this once per rendered row, and compiling a regex each time would be paid
    /// for nothing. Main-thread only, like every other menu-construction path.
    static var issueKeyColorRegex: NSRegularExpression {
        let setting = Defaults[.highlightedProjectKeys]
        if let cached = cachedColorRegex, cached.setting == setting { return cached.regex }
        let regex = makeIssueKeyColorRegex(projects: highlightedProjects(from: setting))
        cachedColorRegex = (setting, regex)
        return regex
    }

    private static var cachedColorRegex: (setting: String, regex: NSRegularExpression)?

    /// The color a highlighted issue key renders in, wherever a key appears — menu rows, PR titles, and
    /// the SwiftUI dialogs via `Color.issueKey` / `Color.forIssueKey`. Which keys qualify is the
    /// `highlightedProjectKeys` setting; with it empty, all of them do.
    ///
    /// Three surfaces deliberately keep their key uncolored. `NSWindow.title` and user-notification
    /// bodies are plain `String` with no attributed form, so they cannot carry one. Red error text in
    /// the transition dialog could, but the red is the message there — punching one blue word through
    /// a failure notice reads as a rendering fault rather than a link.
    ///
    /// `linkColor` rather than a fixed hex: it is the semantic color for "this opens something", which is
    /// exactly what these rows do, and it resolves per appearance instead of being one sRGB value.
    /// `controlAccentColor` was the other semantic candidate and is disqualified — it follows the user's
    /// accent, so on a machine set to graphite the "blue" renders grey.
    static let issueKeyColor = NSColor.linkColor

    /// Every issue key inside `text` colored, the rest left in `base`, optionally cut to `length`
    /// characters with an ellipsis. For text that only *might* contain a key — PR titles. A ticket row's
    /// own key is known to be one already and only asks `isHighlightedKey`; both go through
    /// `issueKeyColorRegex` and `issueKeyColor`, which is what keeps them from drifting.
    ///
    /// Keys are matched against the whole `text` and then dropped if the cut lands inside one, rather than
    /// matching the already-cut string. Truncating first would let `\b` close a match on the stump: a PR
    /// about ABC-1717 cut to "ABC-171…" would render ABC-171 as its key, which is a different, real
    /// ticket rather than an obviously mangled one.
    static func coloringIssueKeys(_ text: String, base: NSColor, truncatedTo length: Int? = nil) -> NSAttributedString {
        let cutAt = length.flatMap { text.count > $0 ? $0 : nil }
        let body = cutAt.map { String(text.prefix($0)) } ?? text
        let kept = (body as NSString).length

        let out = NSMutableAttributedString(string: body, attributes: [.foregroundColor: base])
        let range = NSRange(text.startIndex..., in: text)
        for match in AppDelegate.issueKeyColorRegex.matches(in: text, options: [], range: range)
        where match.range.upperBound <= kept {
            out.addAttribute(.foregroundColor, value: AppDelegate.issueKeyColor, range: match.range)
        }
        if cutAt != nil {
            out.append(NSAttributedString(string: "…", attributes: [.foregroundColor: base]))
        }
        return out
    }

    /// The same thing for SwiftUI: keys colored, every other run left unstyled so the `Text` keeps
    /// whatever the view applies. Goes through the same `issueKeyColorRegex` and `issueKeyColor` as the
    /// AppKit path above, so the two rendering systems cannot disagree about what a key is, what colour
    /// it takes, or which projects the filter admits. No truncation — the dialogs wrap.
    static func attributedColoringIssueKeys(_ text: String) -> AttributedString {
        var out = AttributedString()
        var cursor = text.startIndex
        let range = NSRange(text.startIndex..., in: text)
        for match in AppDelegate.issueKeyColorRegex.matches(in: text, options: [], range: range) {
            guard let keyRange = Range(match.range, in: text) else { continue }
            out += AttributedString(String(text[cursor..<keyRange.lowerBound]))
            var key = AttributedString(String(text[keyRange]))
            key.foregroundColor = Color.issueKey
            out += key
            cursor = keyRange.upperBound
        }
        out += AttributedString(String(text[cursor...]))
        return out
    }

    /// True when the string contains something that looks like a Jira issue key.
    static func containsIssueKey(_ s: String) -> Bool {
        let range = NSRange(s.startIndex..., in: s)
        return AppDelegate.issueKeyRegex.firstMatch(in: s, options: [], range: range) != nil
    }

    /// Hangs the surviving "PRs Without Tickets" rows off the section item as a submenu, once the search
    /// and the per-issue PR collection have both finished. A PR counts as "ticketed" — and is
    /// dropped — when its URL already rendered under a visible issue, or when a Jira issue key
    /// appears in its title or head branch (the ticket may simply be outside the current JQL
    /// window). The branch check needs the GraphQL enrichment, so it runs as a second pass.
    /// Removes the section when nothing survives, which is also what makes the item's presence
    /// meaningful: it only appears when there's at least one PR behind it. Drops stale results
    /// whose item a newer refresh already discarded.
    private func populateMyPRsSubmenu(
        results: [JiraPullRequest],
        excludedURLs: Set<String>,
        item: NSMenuItem,
        separator: NSMenuItem
    ) {
        let removeSection = {
            if self.menu.index(of: item) != -1 { self.menu.removeItem(item) }
            if self.menu.index(of: separator) != -1 { self.menu.removeItem(separator) }
        }
        guard menu.index(of: item) != -1 else { return }

        let candidates = results.filter { pr in
            !excludedURLs.contains(pr.url) && !AppDelegate.containsIssueKey(pr.name)
        }
        guard !candidates.isEmpty else {
            removeSection()
            return
        }

        fetchGithubStatuses(for: candidates) { statusByURL in
            guard self.menu.index(of: item) != -1 else { return }
            let survivors = candidates.filter { pr in
                guard let branch = statusByURL[pr.url]?.headRefName else { return true }
                return !AppDelegate.containsIssueKey(branch)
            }
            guard !survivors.isEmpty else {
                removeSection()
                return
            }
            let submenu = NSMenu()
            for pr in survivors {
                self.addPRMenuItem(pr: pr, ghStatus: statusByURL[pr.url], to: submenu, showOwnership: true)
            }
            item.submenu = submenu
        }
    }

    /// When Jira's dev-status API returns no PRs for an issue, fall back to the GitHub PR index
    /// for PRs whose title contains the issue key (Jira only links PRs when the key is in the
    /// branch name on some integration configs). Deduped by URL before returning so a PR that
    /// somehow appeared in both sources renders once.
    ///
    /// Goes through `GithubPRIndex`, not a search per issue: this runs for every row the menu
    /// builds, and the search budget cannot absorb that. See `GithubPRIndex`.
    private func prsWithGithubFallback(
        _ jiraPRs: [JiraPullRequest],
        issueKey: String,
        completion: @escaping ([JiraPullRequest]) -> Void
    ) {
        let dedup: ([JiraPullRequest]) -> [JiraPullRequest] = { prs in
            var seen = Set<String>()
            return prs.filter { seen.insert($0.url).inserted }
        }

        let orgs = self.githubSearchOrgs
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let token = self.gitHubToken.trimmingCharacters(in: .whitespaces)

        guard jiraPRs.isEmpty, !orgs.isEmpty, !token.isEmpty else {
            completion(dedup(jiraPRs))
            return
        }

        GithubPRIndex.shared.prs(forIssueKey: issueKey, orgs: orgs, token: token) { fallbackPRs in
            completion(dedup(jiraPRs + fallbackPRs))
        }
    }

    /// Fires a GitHub GraphQL fetch per open PR (in parallel) when a token is configured.
    /// Merges results into a [url: status] dict for the renderer. Empty result if no token
    /// or the fetches all fail — callers still render the base 2-line row.
    private func fetchGithubStatuses(
        for prs: [JiraPullRequest],
        completion: @escaping ([String: GithubPRStatus]) -> Void
    ) {
        let token = gitHubToken.trimmingCharacters(in: .whitespaces)
        // Fetch for OPEN and DRAFT (review/CI info, and the isDraft flag itself — GitHub
        // reports drafts as open, so the search path can't tell them apart without this) and
        // MERGED (release/releasing info). DECLINED is skipped to save API calls.
        let candidates = prs.filter {
            let status = $0.status.uppercased()
            return (status == "OPEN" || status == "DRAFT" || status == "MERGED") && $0.url.contains("github.com")
        }
        guard !token.isEmpty, !candidates.isEmpty else {
            completion([:])
            return
        }

        let group = DispatchGroup()
        let syncQueue = DispatchQueue(label: "githubStatus.sync")
        var results: [String: GithubPRStatus] = [:]
        let client = GithubClient()

        for pr in candidates {
            group.enter()
            client.fetchPRStatus(url: pr.url, token: token) { status in
                syncQueue.async {
                    if let status { results[pr.url] = status }
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            completion(results)
        }
    }

    /// Builds one PR row and appends it to the given menu — a ticket's submenu, or the
    /// "PRs Without Tickets" submenu. Renders 3 lines when GitHub data is available (approval /
    /// unresolved / CI on line 3), otherwise 2 lines with the legacy Jira-derived indicator.
    private func addPRMenuItem(
        pr: JiraPullRequest,
        ghStatus: GithubPRStatus?,
        to menu: NSMenu,
        showOwnership: Bool = false
    ) {
        let title = NSMutableAttributedString(string: "")
        title.append(AppDelegate.coloringIssueKeys(pr.name, base: NSColor.labelColor, truncatedTo: 50))
        title.appendNewLine()

        let slug = pr.repoSlug.isEmpty ? "PR" : pr.repoSlug
        title.appendString(string: "\(slug) #\(pr.numberOnly) · ", color: AppDelegate.ownershipMetadata)

        let state = AppDelegate.prStateLabel(status: pr.status, ghStatus: ghStatus)
        title.appendString(string: state.text, color: AppDelegate.menuColor(forHex: state.colorHex))

        if let ghStatus {
            switch pr.status.uppercased() {
            case "OPEN":
                appendLine3(status: ghStatus, into: title)
            case "MERGED":
                appendMergedRelease(status: ghStatus, into: title)
            default:
                break
            }
        } else if pr.status.uppercased() == "OPEN" && pr.isApproved {
            // Fallback when GitHub data isn't available but Jira has an approved flag.
            title.appendString(string: " - ", color: AppDelegate.ownershipMetadata)
            title.appendString(string: "approved", color: AppDelegate.prApprovedColorHex)
        }

        if showOwnership {
            let segments = AppDelegate.ownershipSegments(status: ghStatus)
            if !segments.isEmpty {
                title.appendNewLine()
                for (index, segment) in segments.enumerated() {
                    if index > 0 {
                        title.appendString(string: " · ", color: AppDelegate.ownershipMetadata)
                    }
                    for run in segment {
                        title.appendString(string: run.text, color: run.color)
                    }
                }
            }
        }

        let urlString = pr.url
        let prItem = NSMenuItem()
        prItem.view = PRMenuItemView(
            attributedTitle: title,
            icon: NSImage(systemSymbolName: "arrow.triangle.pull", accessibilityDescription: nil),
            onLeftClick: { modifiers in
                if modifiers.contains(.shift) {
                    if let number = AppDelegate.prNumber(from: urlString) {
                        AppDelegate.putOnClipboard(number)
                        sendNotification(body: "Copied PR #\(number)")
                    }
                    return
                }
                let target = AppDelegate.targetURL(forPR: urlString, modifiers: modifiers)
                if let url = URL(string: target) {
                    NSWorkspace.shared.open(url)
                }
            },
            onRightClick: {
                AppDelegate.putOnClipboard(urlString)
                sendNotification(body: "Copied PR URL")
            }
        )
        menu.addItem(prItem)
    }

    /// Chooses the URL to open for a modifier-click on a PR row.
    /// - plain: the PR itself
    /// - ⌘: Create Release page for the repo
    /// - ⌥: Actions tab
    /// - ⌃: repo homepage
    /// Falls back to the PR URL if the repo base can't be parsed (non-standard host / path).
    static func targetURL(forPR prURL: String, modifiers: NSEvent.ModifierFlags) -> String {
        guard let base = repoBaseURL(from: prURL) else { return prURL }
        if modifiers.contains(.command) { return "\(base)/releases/new" }
        if modifiers.contains(.option)  { return "\(base)/actions" }
        if modifiers.contains(.control) { return base }
        return prURL
    }

    /// Extracts the PR number from a URL like https://github.com/owner/repo/pull/269.
    /// Returns nil if the path isn't a /pull/<n> shape.
    static func prNumber(from prURL: String) -> String? {
        guard let number = ForgePRURL(prURL)?.pullNumber else { return nil }
        return String(number)
    }

    /// Turns a PR URL like https://github.com/owner/repo/pull/42 into
    /// https://github.com/owner/repo — nil if the path isn't at least two segments deep.
    static func repoBaseURL(from prURL: String) -> String? {
        ForgePRURL(prURL)?.repoBase
    }

    /// Adds "approved · N unresolved · CI ✓" (or a subset) as a third line. Elements without
    /// signal are omitted along with their separator.
    private func appendLine3(status: GithubPRStatus, into title: NSMutableAttributedString) {
        // Left as hex: no chromatic colour clears 3:1 across the glass range, so there is nothing to
        // gain, and prApprovedColorHex is shared with BulkMoveDialog, which draws on an opaque sheet.
        var pieces: [(String, NSColor)] = []

        switch status.reviewDecision {
        case "APPROVED":
            pieces.append(("approved", NSColor(hex: AppDelegate.prApprovedColorHex)))
        case "CHANGES_REQUESTED":
            pieces.append(("changes requested", AppDelegate.prAlertColor))
        default:
            break // REVIEW_REQUIRED / nil — no signal worth showing
        }

        let unresolved = status.unresolvedThreads
        let unresolvedColor = unresolved > 0 ? AppDelegate.ownershipAbsent : AppDelegate.ownershipMetadata
        pieces.append(("\(unresolved) unresolved", unresolvedColor))

        if let ci = status.ciState {
            switch ci {
            case "SUCCESS":
                pieces.append(("CI ✓", NSColor(hex: "#2DA44E")))
            case "FAILURE", "ERROR":
                pieces.append(("CI ✗", AppDelegate.prAlertColor))
            case "PENDING", "EXPECTED":
                pieces.append(("CI …", AppDelegate.ownershipMetadata))
            default:
                break
            }
        }

        guard !pieces.isEmpty else { return }
        title.appendNewLine()
        for (index, piece) in pieces.enumerated() {
            if index > 0 {
                title.appendString(string: " · ", color: AppDelegate.ownershipMetadata)
            }
            title.appendString(string: piece.0, color: piece.1)
        }
    }

    /// For merged PRs, appends a third line indicating whether the change has shipped
    /// ("released" — a release was published after this PR merged) or is currently in flight
    /// ("releasing" — the default branch's HEAD commit has checks in flight, i.e. actions running).
    /// Both are heuristics; nothing rendered when neither signal is present.
    private func appendMergedRelease(status: GithubPRStatus, into title: NSMutableAttributedString) {
        guard status.isMerged else { return }

        // "released" wins over "releasing" — if a release is already out, further running
        // workflows are irrelevant to the display.
        if let releasedAt = status.latestReleasePublishedAt,
           let mergedAt = status.mergedAt,
           releasedAt > mergedAt {
            title.appendNewLine()
            title.appendString(string: "released", color: "#2DA44E")
            return
        }

        if let ci = status.defaultBranchCIState, ci == "PENDING" || ci == "EXPECTED" {
            title.appendNewLine()
            title.appendString(string: "releasing", color: "#DAA520")
        }
    }

    private static func ciStateIsFailure(_ state: String?) -> Bool {
        guard let state else { return false }
        return state == "FAILURE" || state == "ERROR"
    }

    /// The state word for a PR row's second line, with its color. GitHub reports drafts as
    /// open, so `isDraft` from the GraphQL enrichment is the only thing that distinguishes
    /// them; Jira's dev-status can also report "DRAFT" directly, and both render the same.
    /// A failed CI run on an open PR outranks the draft marker — it's the more actionable
    /// signal, and it's the precedence the row already used before drafts were surfaced.
    static func prStateLabel(status: String, ghStatus: GithubPRStatus?) -> (text: String, colorHex: String) {
        let upper = status.uppercased()
        if upper == "OPEN" && ciStateIsFailure(ghStatus?.ciState) {
            return ("error", prAlertColorHex)
        }
        if upper == "OPEN" && ghStatus?.isDraft == true {
            return ("draft", prStatusColorHex("DRAFT"))
        }
        return (status.lowercased(), prStatusColorHex(status))
    }

    /// The green an approved review is drawn in, wherever it appears: a PR row's third line, its
    /// Jira-only fallback, and the bulk-move dialog's PR line.
    static let prApprovedColorHex = "#2DA44E"

    /// The red for a declined PR, a changes-requested review and a failed check, as the shared
    /// hex palette carries it. `prAlertColor` is what the menu actually draws.
    static let prAlertColorHex = "#CF222E"

    /// The menu's red for those same states.
    ///
    /// A pair: #CF222E is a true alarm red and holds up in light mode (4.74:1), but on the dark menu it
    /// is 2.64:1 — dark red on dark grey. The dark value is the most saturated red still clearing ΔE00 22
    /// from everything on a PR row (22.1, against the unassigned amber beside it). Redder fails that
    /// distance; lighter stops reading as an alarm. 2.64:1 -> 4.61:1.
    static let prAlertColor = dynamicColor(light: "#CF222E", dark: "#FF576D")

    /// The colour the menu draws a hex from the shared PR palette in.
    ///
    /// Only the alert red differs: the menu needs the lifted dark value, while BulkMoveDialog draws on
    /// an opaque sheet where the original is correct. Routed through one place so a row cannot show the
    /// lifted red on one line and the original on the next — "error" and "CI ✗" appear together.
    static func menuColor(forHex hex: String) -> NSColor {
        hex == prAlertColorHex ? prAlertColor : NSColor(hex: hex)
    }

    /// Color hex for a PR status badge in the menu. Falls back to a neutral gray for
    /// anything outside the four standard dev-status values.
    ///
    /// Still a fixed grey where the row's others are semantic: it is shared with BulkMoveDialog, which
    /// draws on an opaque sheet.
    static func prStatusColorHex(_ status: String) -> String {
        switch status.uppercased() {
        case "MERGED":   return "#2DA44E" // green
        case "OPEN":     return "#DAA520" // goldenrod — readable yellow on light + dark menus
        case "DECLINED": return prAlertColorHex
        case "DRAFT":    return "#DAA520" // yellow — same as open per user preference
        default:         return "#888888"
        }
    }

    @objc
    func quit(_: NSStatusBarButton) {
        NSLog("User click Quit")
        NSApplication.shared.terminate(self)
    }
    
    @objc
    func windowClosed(notification: NSNotification) {
        let window = notification.object as? NSWindow
        if let windowTitle = window?.title {
            if (windowTitle == "Preferences") {
                // Recreate rather than just fire — the refresh rate may have changed.
                scheduleRefreshTimer()
            }
        }
    }

    @objc
    func checkForUpdates() {
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        GithubClient().getLatestRelease { latestRelease in
            if let latestRelease = latestRelease {
                let versionComparison = currentVersion.compare(latestRelease.name.replacingOccurrences(of: "v", with: ""), options: .numeric)
                if versionComparison == .orderedAscending {
                    self.latestReleaseURL = URL(string: latestRelease.htmlUrl)
                    self.appendUpdateItemIfNeeded()
                }
            }
        }
    }

    /// Appends the "New version available" item unless it's already present. Called from
    /// `checkForUpdates` (so it shows even before the next refresh) and at the end of every
    /// `refreshMenu` rebuild (which starts from removeAllItems).
    private func appendUpdateItemIfNeeded() {
        guard let url = latestReleaseURL,
              !menu.items.contains(where: { $0.title == "New version available" })
        else { return }
        let newVersionItem = NSMenuItem(title: "New version available", action: #selector(openLink), keyEquivalent: "")
        newVersionItem.representedObject = url
        menu.addItem(newVersionItem)
    }
}
