// WindowLayoutGuard.swift
// Rectangle

import Cocoa

/// Remembers where every on-screen window sits when the displays sleep or a
/// display disappears from the configuration, and puts the windows back once
/// the display configuration settles again.
///
/// macOS only does its best to relocate windows when a disconnected display
/// reconnects. Some connectors (an HDMI monitor entering power-save while the
/// displays sleep, for example) drop the link entirely, leaving the windows
/// behind on the remaining displays. This guard snapshots the layout before
/// that happens and restores it afterward.
final class WindowLayoutGuard {

    /// A lightweight description of where a window currently is. Used for
    /// plan evaluation without holding on to AccessibilityElements.
    struct CurrentWindowFrame {
        var windowId: CGWindowID?
        var pid: pid_t
        var title: String?
        var frame: CGRect

        init(windowId: CGWindowID?, pid: pid_t, title: String?, frame: CGRect) {
            self.windowId = windowId
            self.pid = pid
            self.title = title
            self.frame = frame
        }

        init(from element: AccessibilityElement) {
            windowId = element.windowId
            pid = element.pid ?? 0
            title = element.title
            frame = element.frame
        }
    }

    /// A window position saved before the display configuration changed.
    struct SavedWindowLayout: Equatable {
        var windowId: CGWindowID?
        var pid: pid_t
        var title: String?
        var screenName: String
        var frame: CGRect
    }

    /// Delay after a wake or configuration change before restoring. Gives
    /// macOS time to finish its own relocation work and HDMI links time to
    /// re-establish before we move anything.
    static let restoreDelaySeconds: TimeInterval = 2.0
    /// Two frames count as "already in place" when every edge is within this
    /// many points.
    static let frameTolerance: CGFloat = 2.0

    private var saved: [SavedWindowLayout] = []
    private var restoreWorkItem: DispatchWorkItem?

    init() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(screensDidSleep),
                                    name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(screensDidWake),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersDidChange),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    // MARK: - Observation

    @objc private func screensDidSleep() {
        guard Defaults.guardWindowLayout.enabled ?? true else { return }
        takeSnapshot()
    }

    @objc private func screensDidWake() {
        scheduleRestore()
    }

    @objc private func screenParametersDidChange() {
        guard Defaults.guardWindowLayout.enabled ?? true else { return }
        if saved.isEmpty {
            // The change may already have moved windows by the time this
            // fires (for example a monitor switched off at its own power
            // button). Snapshot best-effort; a snapshot taken earlier by
            // screensDidSleep is preferred and kept.
            takeSnapshot()
        } else {
            scheduleRestore()
        }
    }

    // MARK: - Snapshot

    private func takeSnapshot() {
        let screenDetection = ScreenDetection()
        saved = AccessibilityElement.getAllWindowElements().compactMap { element in
            guard let windowId = element.windowId,
                  let pid = element.pid,
                  !element.frame.isNull,
                  let screen = screenDetection.detectScreens(using: element)?.currentScreen else { return nil }
            return SavedWindowLayout(windowId: windowId, pid: pid, title: element.title,
                                     screenName: screen.localizedName, frame: element.frame)
        }
    }

    // MARK: - Restore

    private func scheduleRestore() {
        restoreWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.restore() }
        restoreWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelaySeconds, execute: workItem)
    }

    private func restore() {
        guard !saved.isEmpty else { return }
        let elements = AccessibilityElement.getAllWindowElements()
        let current = elements.map { CurrentWindowFrame(from: $0) }
        let availableScreens = Set(NSScreen.screens.map(\.localizedName))
        let plan = Self.planRestore(saved: saved, current: current, availableScreens: availableScreens)

        for entry in plan {
            guard let element = elements.first(where: { Self.matches($0, with: entry) }),
                  let screen = NSScreen.screens.first(where: { $0.localizedName == entry.screenName }) else { continue }
            element.setFrame(Self.constrained(entry.frame, to: screen.adjustedVisibleFrame().screenFlipped))
        }

        // Entries whose display is present are handled (restored or already
        // in place) and dropped. Entries whose display is still missing stay
        // around until it comes back.
        saved = saved.filter { !availableScreens.contains($0.screenName) }
    }

    // MARK: - Pure plan logic

    /// Finds the AX element that belongs to a saved layout, by window id
    /// first and pid plus title as a fallback for windows whose id changed
    /// across the disconnect.
    static func matches(_ element: AccessibilityElement, with entry: SavedWindowLayout) -> Bool {
        if let savedId = entry.windowId, let elementId = element.windowId {
            return savedId == elementId
        }
        return element.pid == entry.pid && (element.title ?? "") == (entry.title ?? "")
    }

    /// Finds the snapshot of the window that belongs to a saved layout: by
    /// window id first, with pid plus title as a fallback for windows whose
    /// id changed across the disconnect.
    static func currentFrame(for entry: SavedWindowLayout, in current: [CurrentWindowFrame]) -> CurrentWindowFrame? {
        if let savedId = entry.windowId,
           let byId = current.first(where: { $0.windowId == savedId }) {
            return byId
        }
        return current.first(where: { $0.pid == entry.pid && ($0.title ?? "") == (entry.title ?? "") })
    }

    /// Decides which saved windows to put back: the display must be available
    /// again, the window must still exist, and it must not already be within
    /// `frameTolerance` of its saved frame.
    static func planRestore(saved: [SavedWindowLayout],
                            current: [CurrentWindowFrame],
                            availableScreens: Set<String>,
                            tolerance: CGFloat = frameTolerance) -> [SavedWindowLayout] {
        saved.filter { entry in
            guard availableScreens.contains(entry.screenName) else { return false }
            guard let match = currentFrame(for: entry, in: current) else { return false }
            return !framesMatch(entry.frame, match.frame, tolerance: tolerance)
        }
    }

    private static func framesMatch(_ first: CGRect, _ second: CGRect, tolerance: CGFloat) -> Bool {
        return abs(first.minX - second.minX) <= tolerance
            && abs(first.minY - second.minY) <= tolerance
            && abs(first.width - second.width) <= tolerance
            && abs(first.height - second.height) <= tolerance
    }

    /// Keeps a saved origin inside the display so a reconnecting display
    /// whose size changed slightly cannot leave a window half off-screen.
    static func constrained(_ frame: CGRect, to screenFrame: CGRect) -> CGRect {
        var result = frame
        if result.minX < screenFrame.minX { result.origin.x = screenFrame.minX }
        if result.minY < screenFrame.minY { result.origin.y = screenFrame.minY }
        if result.maxX > screenFrame.maxX { result.origin.x = screenFrame.maxX - result.width }
        if result.maxY > screenFrame.maxY { result.origin.y = screenFrame.maxY - result.height }
        return result
    }
}