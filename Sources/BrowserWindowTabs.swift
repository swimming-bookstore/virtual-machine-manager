import SwiftUI
import Combine
import AppKit

// MARK: - Fuzzy Subsequence Search & Per-Window Workspace Selection State

enum BrowserTabKind: Equatable, Hashable {
    case machine(key: String)
    case newTab
    case createMachine
}

struct BrowserTab: Identifiable, Equatable {
    let id: UUID
    var kind: BrowserTabKind

    init(id: UUID = UUID(), kind: BrowserTabKind) {
        self.id = id
        self.kind = kind
    }
}

/// Fuzzy subsequence matching for the Left Sidebar `Search` field.
struct FuzzyMatchResult: Equatable {
    let score: Int
    let matchedIndices: Set<Int>

    static func match(_ text: String, query: String) -> FuzzyMatchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return FuzzyMatchResult(score: 0, matchedIndices: []) }
        let chars = Array(text)
        let lowerChars = chars.map { String($0).lowercased() }
        let qChars = Array(trimmed).map { String($0).lowercased() }
        var qi = 0
        var score = 0
        var prev = -2
        var matched: Set<Int> = []
        for ti in 0..<lowerChars.count where qi < qChars.count {
            if lowerChars[ti] == qChars[qi] {
                score += (ti == prev + 1 ? 10 : 1)
                if ti == 0 || chars[ti - 1] == " " || chars[ti - 1] == "-" || chars[ti - 1] == "_" {
                    score += 5
                }
                prev = ti
                matched.insert(ti)
                qi += 1
            }
        }
        guard qi == qChars.count else { return nil }
        return FuzzyMatchResult(score: score, matchedIndices: matched)
    }

    func highlighted(_ text: String, fontSize: CGFloat = 12.5, selected: Bool = false) -> AttributedString {
        var result = AttributedString()
        for (idx, ch) in text.enumerated() {
            var part = AttributedString(String(ch))
            if matchedIndices.contains(idx) {
                part.foregroundColor = .accentColor
                part.font = .system(size: fontSize, weight: .semibold)
            } else if selected {
                part.font = .system(size: fontSize, weight: .semibold)
            }
            result.append(part)
        }
        return result
    }
}

/// Per-window active VM selection state (supports independent multi-window VM selection and preserves existing model contracts).
final class BrowserWindowTabs: ObservableObject {
    let windowID = UUID()
    let isPrimary: Bool
    @Published private(set) var tabs: [BrowserTab]
    @Published var activeTabID: UUID
    let guestSlot: GuestSlot
    let sideTabsSlot: SideTabsSlot

    init(
        isPrimary: Bool = false,
        initialMachineKey: String? = nil,
        guestSlot: GuestSlot = GuestSlot(),
        sideTabsSlot: SideTabsSlot = SideTabsSlot()
    ) {
        self.isPrimary = isPrimary
        self.guestSlot = guestSlot
        self.sideTabsSlot = sideTabsSlot
        let first: BrowserTab
        if let key = initialMachineKey, !key.isEmpty {
            first = BrowserTab(kind: .machine(key: key))
        } else {
            first = BrowserTab(kind: .newTab)
        }
        self.tabs = [first]
        self.activeTabID = first.id
    }

    var activeTab: BrowserTab? {
        tabs.first { $0.id == activeTabID } ?? tabs.first
    }

    var activeMachineKey: String? {
        if case .machine(let key) = activeTab?.kind { return key }
        return nil
    }

    var openMachineKeys: Set<String> {
        Set(tabs.compactMap { tab -> String? in
            if case .machine(let key) = tab.kind { return key }
            return nil
        })
    }

    func selectMachine(key: String) {
        let tab = BrowserTab(id: activeTabID, kind: .machine(key: key))
        tabs = [tab]
        activeTabID = tab.id
    }

    func openNewTab() {
        let tab = BrowserTab(kind: .newTab)
        tabs.append(tab)
        activeTabID = tab.id
    }

    func openCreateMachine() {
        if let existing = tabs.first(where: { $0.kind == .createMachine }) {
            activeTabID = existing.id
            return
        }
        if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
           tabs[currentIdx].kind == .newTab {
            tabs[currentIdx].kind = .createMachine
            activeTabID = tabs[currentIdx].id
            return
        }
        let tab = BrowserTab(kind: .createMachine)
        tabs.append(tab)
        activeTabID = tab.id
    }

    func cancelCreateMachine() {
        for idx in tabs.indices where tabs[idx].kind == .createMachine {
            tabs[idx].kind = .newTab
        }
    }

    func openMachine(key: String) {
        if let existing = tabs.first(where: { $0.kind == .machine(key: key) }) {
            if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
               tabs[currentIdx].kind == .newTab || tabs[currentIdx].kind == .createMachine {
                tabs.remove(at: currentIdx)
            }
            activeTabID = existing.id
            return
        }
        if let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }),
           tabs[currentIdx].kind == .newTab || tabs[currentIdx].kind == .createMachine {
            tabs[currentIdx].kind = .machine(key: key)
            activeTabID = tabs[currentIdx].id
            return
        }
        let tab = BrowserTab(kind: .machine(key: key))
        tabs.append(tab)
        activeTabID = tab.id
    }

    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
        tabs.remove(at: index)
        if tabs.isEmpty {
            return true
        }
        if activeTabID == id {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }
        return false
    }

    func detachMachineTab(_ id: UUID) -> String? {
        guard let tab = tabs.first(where: { $0.id == id }),
              case .machine(let key) = tab.kind else { return nil }
        _ = closeTab(id)
        return key
    }

    func sync(with library: LibraryModel, updateLibrarySelection: Bool = false) {
        let validKeys = Set(library.machines.map(\.key))
        tabs.removeAll { tab in
            if case .machine(let key) = tab.kind {
                return !validKeys.contains(key)
            }
            return false
        }
        if tabs.isEmpty {
            if isPrimary, !library.reopenAsNewTab, let disk = library.selected,
               let machine = library.machines.first(where: { $0.disk == disk }) {
                let tab = BrowserTab(kind: .machine(key: machine.key))
                tabs = [tab]
                activeTabID = tab.id
            } else if !library.reopenAsNewTab, let firstMachine = library.machines.first {
                let tab = BrowserTab(kind: .machine(key: firstMachine.key))
                tabs = [tab]
                activeTabID = tab.id
            } else {
                let fresh = BrowserTab(kind: .newTab)
                tabs = [fresh]
                activeTabID = fresh.id
            }
        } else if !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabs[0].id
        }

        library.registerBrowserWindow(windowID, machineKeys: openMachineKeys)

        if let key = activeMachineKey,
           let machine = library.machines.first(where: { $0.key == key }) {
            let session = library.session(for: machine.disk)
            if guestSlot.session !== session {
                guestSlot.select(session)
            }
            let sideTabs = library.sideTabs(for: machine.disk)
            if sideTabsSlot.session !== sideTabs {
                sideTabsSlot.select(sideTabs)
            }
            if updateLibrarySelection && library.selected != machine.disk {
                library.selected = machine.disk
            }
        } else if updateLibrarySelection && library.selected != nil {
            library.selected = nil
        }
    }
}

