import Cocoa
import ApplicationServices
import ScreenCaptureKit
import Vision
import CoreGraphics
import Darwin

// MARK: - Models

struct RectDict: Codable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double

    init(_ r: CGRect) {
        self.x = (r.origin.x * 10).rounded() / 10
        self.y = (r.origin.y * 10).rounded() / 10
        self.w = (r.size.width * 10).rounded() / 10
        self.h = (r.size.height * 10).rounded() / 10
    }
}

struct PointDict: Codable {
    let x: Double
    let y: Double

    init(_ p: CGPoint) {
        self.x = (p.x * 10).rounded() / 10
        self.y = (p.y * 10).rounded() / 10
    }
}

struct OcrItem: Codable {
    let text: String
    let confidence: Float
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct ChatRowInfo: Codable {
    let index: Int
    let name: String
    let time: String
    let preview: String
    let rawLines: [String]
    let center: PointDict
    let frame: RectDict
}

struct MessageItem: Codable {
    let side: String
    let text: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct StatusOutput: Codable {
    let accessibilityTrusted: Bool
    let screenRecordingGranted: Bool
    let lineRunning: Bool
    let pid: Int32?
    let active: Bool?
    let windowFrame: RectDict?
    let searchFieldFrame: RectDict?
    let chatListFrame: RectDict?
    let visibleRowCount: Int?
    let splitterFrame: RectDict?
    let rightPaneFrame: RectDict?
}

struct ListChatsOutput: Codable {
    let count: Int
    let chats: [ChatRowInfo]
}

struct ReadChatOutput: Codable {
    let chatTitle: String
    let messages: [MessageItem]
    let draftText: String
}

struct OpenChatOutput: Codable {
    let opened: Bool
    let method: String
    let index: Int?
    let query: String?
    let chatTitle: String
}

struct SendMessageOutput: Codable {
    let dryRun: Bool
    let sent: Bool
    let verifiedTitle: String
    let text: String
}

struct ScrollOutput: Codable {
    let scrolled: Bool
    let target: String
    let direction: String
    let amount: Int
}

struct DaemonRequest: Codable {
    let args: [String]
}

struct DaemonResponse: Codable {
    let ok: Bool
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

struct DaemonStatusOutput: Codable {
    let running: Bool
    let socketPath: String
    let cachedPid: Int32?
    let cachedWindowID: UInt32?
    let uptimeMs: Double?
}

struct ErrorOutput: Codable {
    let error: String
}

enum CtlError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

// MARK: - Output Helpers

func encodeJSON<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    guard let str = String(data: data, encoding: .utf8) else {
        throw CtlError.message("Failed to encode JSON output")
    }
    return str
}

func encodeErrorJSON(_ message: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(ErrorOutput(error: message)),
       let str = String(data: data, encoding: .utf8) {
        return str
    }
    return "{\"error\":\"\(message)\"}"
}

func printJSON<T: Encodable>(_ value: T) {
    do {
        print(try encodeJSON(value))
    } catch {
        fputs("\(encodeErrorJSON(error.localizedDescription))\n", stderr)
        exit(1)
    }
}

func fail(_ message: String) -> Never {
    fputs("\(encodeErrorJSON(message))\n", stderr)
    exit(1)
}

// MARK: - Local In-Memory Cache & Socket Config

let daemonSocketDir = (NSHomeDirectory() as NSString).appendingPathComponent(".cache/line-mac-ctl")
let daemonSocketPath = (daemonSocketDir as NSString).appendingPathComponent("line-ctl.sock")

final class WindowCache {
    static let shared = WindowCache()
    var cachedPid: Int32?
    var cachedWindowID: CGWindowID?
    var cachedSCWindow: SCWindow?
    var cachedFilter: SCContentFilter?
    var daemonStartedAt: Double?

    func clear() {
        cachedPid = nil
        cachedWindowID = nil
        cachedSCWindow = nil
        cachedFilter = nil
    }

    func liveBounds(for windowID: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        return CGRect(dictionaryRepresentation: boundsDict)
    }
}

// MARK: - AX Helpers

func findLineApp() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "jp.naver.line.mac").first
}

func getAttr(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, attr as CFString, &val)
    return err == .success ? val : nil
}

func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
    if let s = getAttr(el, attr) as? String, !s.isEmpty {
        return s
    }
    return nil
}

func childrenOf(_ el: AXUIElement) -> [AXUIElement] {
    (getAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func getFrame(_ el: AXUIElement) -> CGRect? {
    var pos = CGPoint.zero
    var size = CGSize.zero
    var gotPos = false
    var gotSize = false

    if let posVal = getAttr(el, kAXPositionAttribute),
       CFGetTypeID(posVal) == AXValueGetTypeID() {
        gotPos = AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
    }
    if let sizeVal = getAttr(el, kAXSizeAttribute),
       CFGetTypeID(sizeVal) == AXValueGetTypeID() {
        gotSize = AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
    }
    if gotPos && gotSize {
        return CGRect(origin: pos, size: size)
    }
    if let frameVal = getAttr(el, "AXFrame"),
       CFGetTypeID(frameVal) == AXValueGetTypeID() {
        var rect = CGRect.zero
        if AXValueGetValue(frameVal as! AXValue, .cgRect, &rect) {
            return rect
        }
    }
    return nil
}

struct LineLayout {
    let app: NSRunningApplication
    let appEl: AXUIElement
    let windowEl: AXUIElement
    let windowFrame: CGRect
    let splitGroupFrame: CGRect?
    let chatListEl: AXUIElement?
    let chatListFrame: CGRect?
    let searchFieldEl: AXUIElement?
    let searchFieldFrame: CGRect?
    let splitterFrame: CGRect?
    let visibleRows: [(index: Int, frame: CGRect)]
    let rightPaneFrame: CGRect?
    let chatHeaderFrame: CGRect?
    let msgListFrame: CGRect?
    let composerFrame: CGRect?
}

func findElementsByRole(root: AXUIElement, roles: Set<String>, maxDepth: Int = 6) -> [(String, AXUIElement, CGRect?)] {
    var results: [(String, AXUIElement, CGRect?)] = []
    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > maxDepth { return }
        if let role = stringAttr(el, kAXRoleAttribute), roles.contains(role) {
            results.append((role, el, getFrame(el)))
        }
        for child in childrenOf(el) {
            walk(child, depth + 1)
        }
    }
    walk(root, 0)
    return results
}

func inspectLayout(requireTrusted: Bool = true) throws -> LineLayout {
    if requireTrusted && !AXIsProcessTrusted() {
        throw CtlError.message("Accessibility permission is not granted (AXIsProcessTrusted = false). Enable your terminal or host app in System Settings > Privacy & Security > Accessibility.")
    }
    guard let app = findLineApp() else {
        throw CtlError.message("LINE (jp.naver.line.mac) is not running.")
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    guard let windows = getAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
        throw CtlError.message("No open LINE windows found. Ensure the main LINE window is open.")
    }

    // Prefer AXStandardWindow, otherwise pick the largest window.
    var chosenWin: AXUIElement?
    var chosenFrame = CGRect.zero
    var chosenIsStandard = false

    for w in windows {
        let subrole = stringAttr(w, kAXSubroleAttribute)
        let isStd = (subrole == "AXStandardWindow")
        let f = getFrame(w) ?? .zero
        let area = f.width * f.height
        let chosenArea = chosenFrame.width * chosenFrame.height
        if chosenWin == nil || (isStd && !chosenIsStandard) || (isStd == chosenIsStandard && area > chosenArea) {
            chosenWin = w
            chosenFrame = f
            chosenIsStandard = isStd
        }
    }

    guard let windowEl = chosenWin, chosenFrame.width > 100 && chosenFrame.height > 100 else {
        throw CtlError.message("Could not locate a valid main LINE window.")
    }

    let winChildren = childrenOf(windowEl)
    let splitGroup = winChildren.first { stringAttr($0, kAXRoleAttribute) == "AXSplitGroup" }
    let splitGroupFrame = splitGroup.flatMap { getFrame($0) }

    var chatListEl: AXUIElement?
    var chatListFrame: CGRect?
    var searchFieldEl: AXUIElement?
    var searchFieldFrame: CGRect?
    var splitterFrame: CGRect?
    var innerRightSplitEl: AXUIElement?
    var innerRightSplitFrame: CGRect?
    var msgListFrame: CGRect?
    var composerFrame: CGRect?

    if let sg = splitGroup {
        for child in childrenOf(sg) {
            let role = stringAttr(child, kAXRoleAttribute) ?? ""
            if role == "AXList" && chatListEl == nil {
                chatListEl = child
                chatListFrame = getFrame(child)
            } else if role == "AXTextField" && searchFieldEl == nil {
                searchFieldEl = child
                searchFieldFrame = getFrame(child)
            } else if role == "AXGrowArea" && splitterFrame == nil {
                splitterFrame = getFrame(child)
            } else if role == "AXSplitGroup" && innerRightSplitEl == nil {
                innerRightSplitEl = child
                innerRightSplitFrame = getFrame(child)
            }
        }
    }

    if let irs = innerRightSplitEl {
        for child in childrenOf(irs) {
            let role = stringAttr(child, kAXRoleAttribute) ?? ""
            if role == "AXList" && msgListFrame == nil {
                msgListFrame = getFrame(child)
            } else if role == "AXTextArea" && composerFrame == nil {
                composerFrame = getFrame(child)
            }
        }
    }

    var visibleRowsRaw: [CGRect] = []
    if let listEl = chatListEl, let listFrame = chatListFrame {
        for child in childrenOf(listEl) {
            guard stringAttr(child, kAXRoleAttribute) == "AXRow",
                  let rf = getFrame(child) else { continue }
            let inter = rf.intersection(listFrame)
            if !inter.isNull && inter.height > 10 {
                visibleRowsRaw.append(rf)
            }
        }
    }
    visibleRowsRaw.sort { $0.minY < $1.minY }
    let visibleRows = visibleRowsRaw.enumerated().map { (index: $0.offset, frame: $0.element) }

    var rightPaneFrame: CGRect?
    var chatHeaderFrame: CGRect?
    let leftDividerX: CGFloat? = splitterFrame?.maxX ?? chatListFrame?.maxX
    if let divX = leftDividerX, chosenFrame.maxX - divX > 80 {
        let paneTopY = splitGroupFrame?.minY ?? chosenFrame.minY
        let pane = CGRect(
            x: divX,
            y: paneTopY,
            width: chosenFrame.maxX - divX,
            height: chosenFrame.maxY - paneTopY
        )
        rightPaneFrame = pane
        let headerBottomY = (innerRightSplitFrame.map { $0.minY + 18 }) ?? (pane.minY + min(72, pane.height * 0.16))
        chatHeaderFrame = CGRect(
            x: pane.minX,
            y: pane.minY,
            width: pane.width,
            height: max(40, headerBottomY - pane.minY)
        )
    }

    return LineLayout(
        app: app,
        appEl: appEl,
        windowEl: windowEl,
        windowFrame: chosenFrame,
        splitGroupFrame: splitGroupFrame,
        chatListEl: chatListEl,
        chatListFrame: chatListFrame,
        searchFieldEl: searchFieldEl,
        searchFieldFrame: searchFieldFrame,
        splitterFrame: splitterFrame,
        visibleRows: visibleRows,
        rightPaneFrame: rightPaneFrame,
        chatHeaderFrame: chatHeaderFrame,
        msgListFrame: msgListFrame,
        composerFrame: composerFrame
    )
}

func dumpAxTree(_ element: AXUIElement, depth: Int = 0, maxDepth: Int = 6, maxNodes: inout Int) {
    if depth > maxDepth || maxNodes <= 0 { return }
    maxNodes -= 1

    let role = stringAttr(element, kAXRoleAttribute) ?? "?"
    let subrole = stringAttr(element, kAXSubroleAttribute)
    let title = stringAttr(element, kAXTitleAttribute)
    let desc = stringAttr(element, kAXDescriptionAttribute)
    let val = stringAttr(element, kAXValueAttribute)
    let frame = getFrame(element)

    var parts = [role]
    if let sr = subrole { parts.append("(\(sr))") }
    if let t = title { parts.append("title=\"\(t.prefix(60))\"") }
    if let d = desc { parts.append("desc=\"\(d.prefix(60))\"") }
    if let v = val {
        let clean = v.replacingOccurrences(of: "\n", with: "\\n")
        parts.append("val=\"\(clean.prefix(80))\"")
    }
    if let f = frame {
        parts.append("frame=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)))")
    }

    let indent = String(repeating: "  ", count: depth)
    print("\(indent)- \(parts.joined(separator: " "))")

    let kids = childrenOf(element)
    for child in kids {
        if maxNodes <= 0 {
            print("\(indent)  ... (truncated)")
            break
        }
        dumpAxTree(child, depth: depth + 1, maxDepth: maxDepth, maxNodes: &maxNodes)
    }
}

// MARK: - ScreenCaptureKit Capture (Stage Manager aware)

func findMainSCWindow(pid: Int32, expectedTitle: String, expectedFrame: CGRect) async throws -> SCWindow? {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let layerZero = content.windows.filter { win in
        win.owningApplication?.processID == pid && win.windowLayer == 0
    }

    let titled = layerZero.filter { ($0.title ?? "") == expectedTitle }
    if let bestTitled = titled.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) {
        return bestTitled
    }

    let fallback = layerZero.filter { $0.isOnScreen && $0.frame.width > 200 && $0.frame.height > 200 }
    return fallback.min { a, b in
        let sa = abs(a.frame.minX - expectedFrame.minX) + abs(a.frame.minY - expectedFrame.minY)
            + abs(a.frame.width - expectedFrame.width) + abs(a.frame.height - expectedFrame.height)
        let sb = abs(b.frame.minX - expectedFrame.minX) + abs(b.frame.minY - expectedFrame.minY)
            + abs(b.frame.width - expectedFrame.width) + abs(b.frame.height - expectedFrame.height)
        return sa < sb
    }
}

func captureWithSC(filter: SCContentFilter, frame: CGRect) async throws -> CGImage {
    let config = SCStreamConfiguration()
    config.width = max(1, Int((frame.width * 2).rounded()))
    config.height = max(1, Int((frame.height * 2).rounded()))
    config.scalesToFit = true
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
}

func captureLineWindow(layout: LineLayout, restoreFocus: Bool = true) async throws -> (image: CGImage, scFrame: CGRect, layout: LineLayout) {
    guard CGPreflightScreenCaptureAccess() else {
        throw CtlError.message("Screen Recording permission is not granted. Enable your terminal or host app in System Settings > Privacy & Security > Screen & System Audio Recording.")
    }

    let pid = layout.app.processIdentifier
    let cache = WindowCache.shared

    func isShrunk(_ rect: CGRect, relativeTo f: CGRect) -> Bool {
        rect.width < f.width * 0.85 || rect.height < f.height * 0.85
    }

    // Fast path: reuse cached SCContentFilter when window ID is still valid & full-size.
    if cache.cachedPid == pid,
       let wid = cache.cachedWindowID,
       let filter = cache.cachedFilter,
       let liveFrame = cache.liveBounds(for: wid),
       !isShrunk(liveFrame, relativeTo: layout.windowFrame) {
        do {
            let img = try await captureWithSC(filter: filter, frame: liveFrame)
            return (img, liveFrame, layout)
        } catch {
            cache.clear()
        }
    }

    // Resolve SCWindow (using cached window ID after Stage Manager wake if possible).
    let expectedTitle = stringAttr(layout.windowEl, kAXTitleAttribute) ?? "LINE"
    var scWindow: SCWindow
    if cache.cachedPid == pid, let cached = cache.cachedSCWindow {
        scWindow = cached
    } else {
        guard let found = try await findMainSCWindow(pid: pid, expectedTitle: expectedTitle, expectedFrame: layout.windowFrame) else {
            throw CtlError.message("No capturable LINE window found via ScreenCaptureKit.")
        }
        scWindow = found
        cache.cachedPid = pid
        cache.cachedWindowID = found.windowID
        cache.cachedSCWindow = found
        cache.cachedFilter = SCContentFilter(desktopIndependentWindow: found)
    }

    var activeLayout = layout
    var previousApp: NSRunningApplication? = nil
    var captureFrame = cache.liveBounds(for: scWindow.windowID) ?? scWindow.frame

    if isShrunk(captureFrame, relativeTo: layout.windowFrame) {
        previousApp = NSWorkspace.shared.frontmostApplication
        layout.app.activate()
        var lastStable: CGRect? = nil
        for _ in 0..<30 {
            sleepMs(35)
            if let live = cache.liveBounds(for: scWindow.windowID) {
                captureFrame = live
                if !isShrunk(live, relativeTo: layout.windowFrame) {
                    if let prev = lastStable,
                       abs(live.minX - prev.minX) <= 2,
                       abs(live.minY - prev.minY) <= 2,
                       abs(live.width - prev.width) <= 2,
                       abs(live.height - prev.height) <= 2 {
                        activeLayout = (try? inspectLayout()) ?? layout
                        break
                    }
                    lastStable = live
                }
            } else if let refreshed = try await findMainSCWindow(pid: pid, expectedTitle: expectedTitle, expectedFrame: layout.windowFrame) {
                scWindow = refreshed
                cache.cachedPid = pid
                cache.cachedWindowID = refreshed.windowID
                cache.cachedSCWindow = refreshed
                cache.cachedFilter = SCContentFilter(desktopIndependentWindow: refreshed)
                captureFrame = refreshed.frame
                if !isShrunk(captureFrame, relativeTo: layout.windowFrame) {
                    activeLayout = (try? inspectLayout()) ?? layout
                    break
                }
            }
        }
    }

    let filter = cache.cachedFilter ?? SCContentFilter(desktopIndependentWindow: scWindow)
    let image: CGImage
    do {
        image = try await captureWithSC(filter: filter, frame: captureFrame)
    } catch {
        // One clean retry after invalidating cache.
        cache.clear()
        guard let fresh = try await findMainSCWindow(pid: pid, expectedTitle: expectedTitle, expectedFrame: activeLayout.windowFrame) else {
            throw error
        }
        let freshFilter = SCContentFilter(desktopIndependentWindow: fresh)
        cache.cachedPid = pid
        cache.cachedWindowID = fresh.windowID
        cache.cachedSCWindow = fresh
        cache.cachedFilter = freshFilter
        captureFrame = fresh.frame
        image = try await captureWithSC(filter: freshFilter, frame: captureFrame)
    }

    activeLayout = (try? inspectLayout()) ?? activeLayout

    if restoreFocus, let prev = previousApp, prev.processIdentifier != pid {
        prev.activate()
    }

    return (image, captureFrame, activeLayout)
}

// MARK: - Apple Vision OCR (on-device)

func ocrRegion(windowImage: CGImage, windowFrame: CGRect, screenRect: CGRect) throws -> [OcrItem] {
    let clamped = screenRect.intersection(windowFrame)
    guard !clamped.isNull && clamped.width > 4 && clamped.height > 4 else {
        return []
    }

    let sx = CGFloat(windowImage.width) / windowFrame.width
    let sy = CGFloat(windowImage.height) / windowFrame.height

    let pixelRect = CGRect(
        x: ((clamped.minX - windowFrame.minX) * sx).rounded(.down),
        y: ((clamped.minY - windowFrame.minY) * sy).rounded(.down),
        width: (clamped.width * sx).rounded(.up),
        height: (clamped.height * sy).rounded(.up)
    ).intersection(CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height))

    guard !pixelRect.isNull && pixelRect.width > 2 && pixelRect.height > 2,
          let cropped = windowImage.cropping(to: pixelRect) else {
        return []
    }

    var recognitionError: Error?
    var observations: [VNRecognizedTextObservation] = []

    let request = VNRecognizeTextRequest { req, err in
        if let err = err {
            recognitionError = err
            return
        }
        observations = (req.results as? [VNRecognizedTextObservation]) ?? []
    }
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = ["zh-Hant", "zh-Hans", "en-US", "ja-JP"]

    let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
    try handler.perform([request])
    if let err = recognitionError {
        throw err
    }

    var items: [OcrItem] = []
    for obs in observations {
        guard let best = obs.topCandidates(1).first else { continue }
        let trimmed = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }

        let bbox = obs.boundingBox
        // Vision boundingBox uses normalized bottom-left coordinates.
        let itemX = clamped.minX + bbox.minX * clamped.width
        let itemY = clamped.minY + (1.0 - bbox.maxY) * clamped.height
        let itemW = bbox.width * clamped.width
        let itemH = bbox.height * clamped.height

        items.append(OcrItem(
            text: trimmed,
            confidence: best.confidence,
            x: (Double(itemX) * 10).rounded() / 10,
            y: (Double(itemY) * 10).rounded() / 10,
            w: (Double(itemW) * 10).rounded() / 10,
            h: (Double(itemH) * 10).rounded() / 10
        ))
    }

    items.sort { a, b in
        if abs(a.y - b.y) <= 6.0 {
            return a.x < b.x
        }
        return a.y < b.y
    }
    return items
}

// MARK: - Input Helpers

func sleepMs(_ ms: Int) {
    usleep(useconds_t(ms * 1000))
}

func activateLine(_ app: NSRunningApplication) {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
        return
    }
    app.activate()
    for _ in 0..<10 {
        sleepMs(15)
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            return
        }
    }
}

func click(at point: CGPoint) {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return }
    if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
    }
    sleepMs(10)
    if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
        down.post(tap: .cghidEventTap)
    }
    sleepMs(15)
    if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
        up.post(tap: .cghidEventTap)
    }
}

func pressKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return }
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true) {
        down.flags = flags
        down.post(tap: .cghidEventTap)
    }
    sleepMs(10)
    if let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
        up.flags = flags
        up.post(tap: .cghidEventTap)
    }
}

func pasteText(_ text: String) {
    let pb = NSPasteboard.general
    let previous = pb.string(forType: .string)

    pb.clearContents()
    pb.setString(text, forType: .string)
    sleepMs(15)

    // Cmd+V (keyCode 9 = 'v')
    pressKey(keyCode: 9, flags: .maskCommand)
    sleepMs(80)

    if let prev = previous {
        pb.clearContents()
        pb.setString(prev, forType: .string)
    }
}

func scrollWheel(at point: CGPoint, deltaY: Int32) {
    guard let src = CGEventSource(stateID: .hidSystemState) else { return }
    if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
    }
    sleepMs(30)
    if let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0) {
        ev.post(tap: .cghidEventTap)
    }
}

// MARK: - Higher-level Operations

func extractChatList(layout: LineLayout, restoreFocus: Bool = true) async throws -> [ChatRowInfo] {
    let (img, scFrame, updatedLayout) = try await captureLineWindow(layout: layout, restoreFocus: restoreFocus)
    guard let listFrame = updatedLayout.chatListFrame else {
        throw CtlError.message("Chat list (AXList) not found in LINE window.")
    }
    let ocrItems = try ocrRegion(windowImage: img, windowFrame: scFrame, screenRect: listFrame)

    var rows: [ChatRowInfo] = []
    for row in updatedLayout.visibleRows {
        let rf = row.frame
        let itemsInRow = ocrItems.filter { item in
            let cy = item.y + item.h / 2.0
            let inRowY = cy >= Double(rf.minY) && cy <= Double(rf.maxY)
            let inAvatar = item.x < Double(rf.minX) + 64.0 && (item.x + item.w) < Double(rf.minX) + 84.0
            return inRowY && !inAvatar
        }.sorted { a, b in
            if abs(a.y - b.y) <= 6.0 { return a.x < b.x }
            return a.y < b.y
        }

        var name = ""
        var time = ""
        var previewParts: [String] = []
        let rawLines = itemsInRow.map { $0.text }

        if let first = itemsInRow.first {
            let topY = first.y
            var nameParts: [String] = []
            for item in itemsInRow {
                let onTopLine = abs(item.y - topY) <= max(10.0, first.h * 0.8)
                if onTopLine {
                    if item.x > Double(rf.minX + rf.width * 0.65) {
                        time = time.isEmpty ? item.text : "\(time) \(item.text)"
                    } else {
                        nameParts.append(item.text)
                    }
                } else {
                    previewParts.append(item.text)
                }
            }
            name = nameParts.joined(separator: " ")
        }

        let center = CGPoint(x: rf.midX, y: rf.midY)
        rows.append(ChatRowInfo(
            index: row.index,
            name: name,
            time: time,
            preview: previewParts.joined(separator: " "),
            rawLines: rawLines,
            center: PointDict(center),
            frame: RectDict(rf)
        ))
    }
    return rows
}

func readRightPaneHeader(layout: LineLayout, restoreFocus: Bool = true) async throws -> String {
    let (img, scFrame, updatedLayout) = try await captureLineWindow(layout: layout, restoreFocus: restoreFocus)
    guard let headerRect = updatedLayout.chatHeaderFrame else {
        throw CtlError.message("Right conversation pane header could not be determined from LINE layout.")
    }
    let items = try ocrRegion(windowImage: img, windowFrame: scFrame, screenRect: headerRect)
    return items.map { $0.text }.joined(separator: " ")
}

func readChatState(layout: LineLayout) async throws -> ReadChatOutput {
    let (img, scFrame, updatedLayout) = try await captureLineWindow(layout: layout, restoreFocus: true)
    guard let pane = updatedLayout.rightPaneFrame,
          let headerRect = updatedLayout.chatHeaderFrame else {
        throw CtlError.message("Right conversation pane could not be determined from LINE layout.")
    }
    let composerH: CGFloat = min(120, pane.height * 0.25)
    let composerRect = updatedLayout.composerFrame ?? CGRect(x: pane.minX, y: pane.maxY - composerH, width: pane.width, height: composerH)
    let messagesRect = updatedLayout.msgListFrame ?? CGRect(x: pane.minX, y: headerRect.maxY, width: pane.width, height: max(0, composerRect.minY - headerRect.maxY))

    // Single OCR pass over the full right pane, partitioned into header / messages / composer by Y.
    let paneItems = try ocrRegion(windowImage: img, windowFrame: scFrame, screenRect: pane)
    let headerItems = paneItems.filter { ($0.y + $0.h / 2.0) <= Double(headerRect.maxY) }
    let composerItems = paneItems.filter { ($0.y + $0.h / 2.0) >= Double(composerRect.minY) }
    let msgItems = paneItems.filter {
        let cy = $0.y + $0.h / 2.0
        return cy >= Double(messagesRect.minY) && cy <= Double(messagesRect.maxY)
    }

    let messages: [MessageItem] = msgItems.map { item in
        let relStartX = (item.x - Double(pane.minX)) / Double(pane.width)
        let relEndX = (item.x + item.w - Double(pane.minX)) / Double(pane.width)
        let relMidX = (relStartX + relEndX) / 2.0
        let relWidth = item.w / Double(pane.width)

        let side: String
        if relMidX > 0.58 {
            side = "outgoing"
        } else if relMidX < 0.45 {
            side = "incoming"
        } else if relWidth > 0.55 {
            let leftGap = relStartX
            let rightGap = 1.0 - relEndX
            side = leftGap < rightGap ? "incoming" : "outgoing"
        } else {
            side = "center"
        }

        return MessageItem(side: side, text: item.text, x: item.x, y: item.y, w: item.w, h: item.h)
    }

    return ReadChatOutput(
        chatTitle: headerItems.map { $0.text }.joined(separator: " "),
        messages: messages,
        draftText: composerItems.map { $0.text }.joined(separator: " ")
    )
}

func matchesQuery(_ row: ChatRowInfo, _ query: String) -> Bool {
    let q = query.lowercased()
    if row.name.lowercased().contains(q) { return true }
    if row.rawLines.contains(where: { $0.lowercased().contains(q) }) { return true }
    return false
}

func openChat(query: String?, index: Int?) async throws -> OpenChatOutput {
    let layout = try inspectLayout()
    activateLine(layout.app)

    if let idx = index {
        guard idx >= 0 && idx < layout.visibleRows.count else {
            throw CtlError.message("Row index \(idx) out of range (0..<\(layout.visibleRows.count)).")
        }
        let rf = layout.visibleRows[idx].frame
        click(at: CGPoint(x: rf.midX, y: rf.midY))
        sleepMs(180)
        let updated = try inspectLayout()
        let title = try await readRightPaneHeader(layout: updated, restoreFocus: false)
        return OpenChatOutput(opened: true, method: "index", index: idx, query: nil, chatTitle: title)
    }

    guard let q = query, !q.isEmpty else {
        throw CtlError.message("Provide either <query> or --index <N>.")
    }

    // First check currently visible rows via OCR.
    let currentRows = try await extractChatList(layout: layout, restoreFocus: false)
    if let hit = currentRows.first(where: { matchesQuery($0, q) }) {
        click(at: CGPoint(x: hit.center.x, y: hit.center.y))
        sleepMs(180)
        let updated = try inspectLayout()
        let title = try await readRightPaneHeader(layout: updated, restoreFocus: false)
        return OpenChatOutput(opened: true, method: "visible-row", index: hit.index, query: q, chatTitle: title)
    }

    // Otherwise search using LINE's AXTextField search box.
    guard let searchFrame = layout.searchFieldFrame else {
        throw CtlError.message("Search field (AXTextField) not found in LINE window.")
    }
    click(at: CGPoint(x: searchFrame.midX, y: searchFrame.midY))
    sleepMs(50)
    // Select all (Cmd+A = keyCode 0) + Backspace (keyCode 51)
    pressKey(keyCode: 0, flags: .maskCommand)
    sleepMs(25)
    pressKey(keyCode: 51)
    sleepMs(30)
    pasteText(q)
    sleepMs(450)

    let afterSearchLayout = try inspectLayout()
    let (searchImg, searchScFrame, freshLayout) = try await captureLineWindow(layout: afterSearchLayout, restoreFocus: false)

    // First try matching structured AXList rows if available.
    if let listFrame = freshLayout.chatListFrame, !freshLayout.visibleRows.isEmpty {
        let listOcr = try ocrRegion(windowImage: searchImg, windowFrame: searchScFrame, screenRect: listFrame)
        let searchedRows: [ChatRowInfo] = freshLayout.visibleRows.map { row in
            let rf = row.frame
            let itemsInRow = listOcr.filter { item in
                let cy = item.y + item.h / 2.0
                let inRowY = cy >= Double(rf.minY) && cy <= Double(rf.maxY)
                let inAvatar = item.x < Double(rf.minX) + 64.0 && (item.x + item.w) < Double(rf.minX) + 84.0
                return inRowY && !inAvatar
            }.sorted { a, b in
                if abs(a.y - b.y) <= 6.0 { return a.x < b.x }
                return a.y < b.y
            }
            let rawLines = itemsInRow.map { $0.text }
            let name = itemsInRow.first?.text ?? ""
            return ChatRowInfo(
                index: row.index,
                name: name,
                time: "",
                preview: rawLines.dropFirst().joined(separator: " "),
                rawLines: rawLines,
                center: PointDict(CGPoint(x: rf.midX, y: rf.midY)),
                frame: RectDict(rf)
            )
        }
        if let match = searchedRows.first(where: { matchesQuery($0, q) }) {
            click(at: CGPoint(x: match.center.x, y: match.center.y))
            sleepMs(200)
            let finalLayout = try inspectLayout()
            let title = try await readRightPaneHeader(layout: finalLayout, restoreFocus: false)
            return OpenChatOutput(opened: true, method: "search-row", index: match.index, query: q, chatTitle: title)
        }
    }

    // Fallback: OCR the left pane below the search field and require an exact substring match.
    let leftPaneMinX = freshLayout.chatListFrame?.minX ?? (freshLayout.windowFrame.minX + 62)
    let leftPaneMaxX = freshLayout.splitterFrame?.minX ?? freshLayout.chatListFrame?.maxX ?? (leftPaneMinX + 312)
    let resultsRect = CGRect(
        x: leftPaneMinX,
        y: searchFrame.maxY,
        width: max(0, leftPaneMaxX - leftPaneMinX),
        height: max(0, freshLayout.windowFrame.maxY - searchFrame.maxY)
    )
    let rawItems = try ocrRegion(windowImage: searchImg, windowFrame: searchScFrame, screenRect: resultsRect)
    let qLower = q.lowercased()
    guard let matchItem = rawItems.first(where: { item in
        let rightOfAvatar = item.x >= Double(leftPaneMinX) + 64.0
        return rightOfAvatar && item.text.lowercased().contains(qLower)
    }) else {
        throw CtlError.message("No chat matching '\(q)' found in search results.")
    }
    click(at: CGPoint(x: matchItem.x + matchItem.w / 2.0, y: matchItem.y + matchItem.h / 2.0))
    sleepMs(200)

    let finalLayout = try inspectLayout()
    let title = try await readRightPaneHeader(layout: finalLayout, restoreFocus: false)
    return OpenChatOutput(opened: true, method: "search-ocr", index: nil, query: q, chatTitle: title)
}

func sendMessage(text: String, toChat: String?, expectTitle: String?, dryRun: Bool) async throws -> SendMessageOutput {
    if let chat = toChat {
        _ = try await openChat(query: chat, index: nil)
    }

    let layout = try inspectLayout()
    let currentTitle = try await readRightPaneHeader(layout: layout, restoreFocus: false)

    let requiredTitle = expectTitle ?? toChat
    if let req = requiredTitle, !req.isEmpty {
        if !currentTitle.lowercased().contains(req.lowercased()) {
            throw CtlError.message("Title verification failed: expected '\(req)', but current header OCR reads '\(currentTitle)'. Aborted without sending.")
        }
    }

    guard let pane = layout.rightPaneFrame else {
        throw CtlError.message("Right conversation pane could not be determined.")
    }

    activateLine(layout.app)

    // Reuse AX composerFrame directly; only walk the full AX tree if missing.
    let inputPoint: CGPoint
    if let cf = layout.composerFrame {
        inputPoint = CGPoint(x: cf.midX, y: cf.midY)
    } else {
        let activeLayout = (try? inspectLayout()) ?? layout
        if let cf = activeLayout.composerFrame {
            inputPoint = CGPoint(x: cf.midX, y: cf.midY)
        } else {
            let candidates = findElementsByRole(root: activeLayout.windowEl, roles: ["AXTextArea", "AXTextField"], maxDepth: 8)
            let composerElFrame = candidates.compactMap { (_, _, frame) -> CGRect? in
                guard let f = frame else { return nil }
                if f.midX >= pane.minX && f.midX <= pane.maxX && f.midY >= pane.minY + pane.height * 0.6 {
                    return f
                }
                return nil
            }.first
            if let cf = composerElFrame {
                inputPoint = CGPoint(x: cf.midX, y: cf.midY)
            } else {
                inputPoint = CGPoint(x: pane.minX + 120, y: pane.maxY - 55)
            }
        }
    }

    click(at: inputPoint)
    sleepMs(35)
    pasteText(text)
    sleepMs(20)

    if dryRun {
        return SendMessageOutput(dryRun: true, sent: false, verifiedTitle: currentTitle, text: text)
    }

    // Return key (keyCode 36)
    pressKey(keyCode: 36)
    sleepMs(40)
    return SendMessageOutput(dryRun: false, sent: true, verifiedTitle: currentTitle, text: text)
}

func usageText() -> String {
    """
    Usage: line-ctl <subcommand> [options]

    Subcommands:
      status
      dump-ax
      list-chats
      read-chat
      open-chat <query> | --index <N>
      send-message <text> [--to <chat>] [--expect-title <substr>] [--dry-run]
      scroll <list|chat> <up|down> [--amount N]
      daemon
      daemon-status
      daemon-stop
    """
}

// MARK: - Command Dispatch & Unix Domain Socket Daemon

func executeCommand(args: [String], runningInDaemon: Bool) async throws -> String {
    guard let cmd = args.first else {
        throw CtlError.message(usageText())
    }
    let rest = Array(args.dropFirst())

    switch cmd {
    case "status":
        let trusted = AXIsProcessTrusted()
        let screenOK = CGPreflightScreenCaptureAccess()
        guard let app = findLineApp() else {
            return try encodeJSON(StatusOutput(
                accessibilityTrusted: trusted,
                screenRecordingGranted: screenOK,
                lineRunning: false,
                pid: nil,
                active: nil,
                windowFrame: nil,
                searchFieldFrame: nil,
                chatListFrame: nil,
                visibleRowCount: nil,
                splitterFrame: nil,
                rightPaneFrame: nil
            ))
        }
        if !trusted {
            return try encodeJSON(StatusOutput(
                accessibilityTrusted: false,
                screenRecordingGranted: screenOK,
                lineRunning: true,
                pid: app.processIdentifier,
                active: app.isActive,
                windowFrame: nil,
                searchFieldFrame: nil,
                chatListFrame: nil,
                visibleRowCount: nil,
                splitterFrame: nil,
                rightPaneFrame: nil
            ))
        }
        let layout = try inspectLayout(requireTrusted: true)
        return try encodeJSON(StatusOutput(
            accessibilityTrusted: true,
            screenRecordingGranted: screenOK,
            lineRunning: true,
            pid: layout.app.processIdentifier,
            active: layout.app.isActive,
            windowFrame: RectDict(layout.windowFrame),
            searchFieldFrame: layout.searchFieldFrame.map(RectDict.init),
            chatListFrame: layout.chatListFrame.map(RectDict.init),
            visibleRowCount: layout.visibleRows.count,
            splitterFrame: layout.splitterFrame.map(RectDict.init),
            rightPaneFrame: layout.rightPaneFrame.map(RectDict.init)
        ))

    case "dump-ax":
        let layout = try inspectLayout()
        var lines: [String] = []
        var budget = 200
        func captureTree(_ element: AXUIElement, depth: Int = 0) {
            if depth > 6 || budget <= 0 { return }
            budget -= 1
            let role = stringAttr(element, kAXRoleAttribute) ?? "?"
            let subrole = stringAttr(element, kAXSubroleAttribute)
            let title = stringAttr(element, kAXTitleAttribute)
            let desc = stringAttr(element, kAXDescriptionAttribute)
            let val = stringAttr(element, kAXValueAttribute)
            let frame = getFrame(element)
            var parts = [role]
            if let sr = subrole { parts.append("(\(sr))") }
            if let t = title { parts.append("title=\"\(t.prefix(60))\"") }
            if let d = desc { parts.append("desc=\"\(d.prefix(60))\"") }
            if let v = val {
                parts.append("val=\"\(v.replacingOccurrences(of: "\n", with: "\\n").prefix(80))\"")
            }
            if let f = frame {
                parts.append("frame=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height)))")
            }
            let indent = String(repeating: "  ", count: depth)
            lines.append("\(indent)- \(parts.joined(separator: " "))")
            for child in childrenOf(element) {
                if budget <= 0 {
                    lines.append("\(indent)  ... (truncated)")
                    break
                }
                captureTree(child, depth: depth + 1)
            }
        }
        captureTree(layout.windowEl)
        return lines.joined(separator: "\n")

    case "list-chats":
        let layout = try inspectLayout()
        let chats = try await extractChatList(layout: layout)
        return try encodeJSON(ListChatsOutput(count: chats.count, chats: chats))

    case "read-chat":
        let layout = try inspectLayout()
        let state = try await readChatState(layout: layout)
        return try encodeJSON(state)

    case "open-chat":
        var index: Int?
        var queryParts: [String] = []
        var i = 0
        while i < rest.count {
            if rest[i] == "--index" {
                guard i + 1 < rest.count, let parsed = Int(rest[i + 1]) else {
                    throw CtlError.message("--index requires an integer value.")
                }
                index = parsed
                i += 2
            } else {
                queryParts.append(rest[i])
                i += 1
            }
        }
        let query = queryParts.isEmpty ? nil : queryParts.joined(separator: " ")
        let out = try await openChat(query: query, index: index)
        return try encodeJSON(out)

    case "send-message":
        var toChat: String?
        var expectTitle: String?
        var dryRun = false
        var textParts: [String] = []
        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--to":
                guard i + 1 < rest.count else { throw CtlError.message("--to requires a value.") }
                toChat = rest[i + 1]
                i += 2
            case "--expect-title":
                guard i + 1 < rest.count else { throw CtlError.message("--expect-title requires a value.") }
                expectTitle = rest[i + 1]
                i += 2
            case "--dry-run":
                dryRun = true
                i += 1
            default:
                textParts.append(rest[i])
                i += 1
            }
        }
        let text = textParts.joined(separator: " ")
        guard !text.isEmpty else {
            throw CtlError.message("send-message requires message text.")
        }
        let out = try await sendMessage(text: text, toChat: toChat, expectTitle: expectTitle, dryRun: dryRun)
        return try encodeJSON(out)

    case "scroll":
        guard rest.count >= 2 else {
            throw CtlError.message("Usage: line-ctl scroll <list|chat> <up|down> [--amount N]")
        }
        let target = rest[0]
        let direction = rest[1]
        var amount = 6
        var i = 2
        while i < rest.count {
            if rest[i] == "--amount" {
                guard i + 1 < rest.count, let parsed = Int(rest[i + 1]), parsed > 0 else {
                    throw CtlError.message("--amount requires a positive integer.")
                }
                amount = parsed
                i += 2
            } else {
                throw CtlError.message("Unknown option for scroll: \(rest[i])")
            }
        }
        let layout = try inspectLayout()
        let rect: CGRect
        switch target {
        case "list":
            guard let r = layout.chatListFrame else { throw CtlError.message("Chat list frame not found.") }
            rect = r
        case "chat":
            guard let r = layout.rightPaneFrame else { throw CtlError.message("Right pane frame not found.") }
            rect = r
        default:
            throw CtlError.message("Scroll target must be 'list' or 'chat'.")
        }
        let sign: Int32
        switch direction {
        case "up": sign = 1
        case "down": sign = -1
        default: throw CtlError.message("Scroll direction must be 'up' or 'down'.")
        }
        activateLine(layout.app)
        scrollWheel(at: CGPoint(x: rect.midX, y: rect.midY), deltaY: sign * Int32(amount))
        return try encodeJSON(ScrollOutput(scrolled: true, target: target, direction: direction, amount: amount))

    case "daemon-status":
        if runningInDaemon {
            let uptime = WindowCache.shared.daemonStartedAt.map { ((CFAbsoluteTimeGetCurrent() * 1000) - $0).rounded() }
            return try encodeJSON(DaemonStatusOutput(
                running: true,
                socketPath: daemonSocketPath,
                cachedPid: WindowCache.shared.cachedPid,
                cachedWindowID: WindowCache.shared.cachedWindowID,
                uptimeMs: uptime
            ))
        } else {
            return try encodeJSON(DaemonStatusOutput(
                running: false,
                socketPath: daemonSocketPath,
                cachedPid: nil,
                cachedWindowID: nil,
                uptimeMs: nil
            ))
        }

    case "-h", "--help", "help":
        return usageText()

    default:
        throw CtlError.message("Unknown subcommand '\(cmd)'.\n\(usageText())")
    }
}

func makeUnixSockAddr(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count <= maxLen else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
        bytes.withUnsafeBytes { src in
            ptr.copyMemory(from: src)
        }
    }
    return addr
}

func readAllFromFD(_ fd: Int32) -> Data {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 {
            data.append(buf, count: n)
        } else {
            break
        }
    }
    return data
}

func writeAllToFD(_ fd: Int32, data: Data) {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < data.count {
            let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
            if n <= 0 { break }
            sent += n
        }
    }
}

func sendToDaemon(args: [String]) -> DaemonResponse? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }

    guard var addr = makeUnixSockAddr(daemonSocketPath) else { return nil }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saddr in
            Darwin.connect(fd, saddr, addrLen)
        }
    }
    guard rc == 0 else { return nil }

    guard let reqData = try? JSONEncoder().encode(DaemonRequest(args: args)) else { return nil }
    writeAllToFD(fd, data: reqData)
    Darwin.shutdown(fd, SHUT_WR)

    let respData = readAllFromFD(fd)
    return try? JSONDecoder().decode(DaemonResponse.self, from: respData)
}

func runDaemon() async throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: daemonSocketDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? fm.removeItem(atPath: daemonSocketPath)

    let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard serverFD >= 0 else {
        throw CtlError.message("Failed to create Unix socket.")
    }
    defer {
        Darwin.close(serverFD)
        try? fm.removeItem(atPath: daemonSocketPath)
    }

    guard var addr = makeUnixSockAddr(daemonSocketPath) else {
        throw CtlError.message("Socket path too long: \(daemonSocketPath)")
    }
    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bindRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saddr in
            Darwin.bind(serverFD, saddr, addrLen)
        }
    }
    guard bindRC == 0 else {
        throw CtlError.message("Failed to bind socket at \(daemonSocketPath): errno=\(errno)")
    }
    Darwin.chmod(daemonSocketPath, 0o600)
    guard Darwin.listen(serverFD, 16) == 0 else {
        throw CtlError.message("Failed to listen on socket: errno=\(errno)")
    }

    WindowCache.shared.daemonStartedAt = CFAbsoluteTimeGetCurrent() * 1000

    // Pre-warm window ID cache on startup if LINE is already running and permissions are granted.
    if AXIsProcessTrusted() && CGPreflightScreenCaptureAccess(),
       let layout = try? inspectLayout(requireTrusted: true) {
        let pid = layout.app.processIdentifier
        let title = stringAttr(layout.windowEl, kAXTitleAttribute) ?? "LINE"
        if let scw = try? await findMainSCWindow(pid: pid, expectedTitle: title, expectedFrame: layout.windowFrame) {
            WindowCache.shared.cachedPid = pid
            WindowCache.shared.cachedWindowID = scw.windowID
            WindowCache.shared.cachedSCWindow = scw
            WindowCache.shared.cachedFilter = SCContentFilter(desktopIndependentWindow: scw)
        }
    }

    fputs("line-ctl daemon listening on \(daemonSocketPath)\n", stderr)
    fflush(stderr)

    while true {
        let clientFD = Darwin.accept(serverFD, nil, nil)
        if clientFD < 0 {
            if errno == EINTR { continue }
            break
        }
        let reqData = readAllFromFD(clientFD)
        guard let req = try? JSONDecoder().decode(DaemonRequest.self, from: reqData) else {
            let resp = DaemonResponse(ok: false, stdout: "", stderr: encodeErrorJSON("Invalid daemon request"), exitCode: 1)
            if let out = try? JSONEncoder().encode(resp) { writeAllToFD(clientFD, data: out) }
            Darwin.close(clientFD)
            continue
        }

        if req.args.first == "daemon-stop" {
            let resp = DaemonResponse(ok: true, stdout: "{\"stopped\":true}", stderr: "", exitCode: 0)
            if let out = try? JSONEncoder().encode(resp) { writeAllToFD(clientFD, data: out) }
            Darwin.close(clientFD)
            break
        }

        let resp: DaemonResponse
        do {
            let output = try await executeCommand(args: req.args, runningInDaemon: true)
            resp = DaemonResponse(ok: true, stdout: output, stderr: "", exitCode: 0)
        } catch {
            resp = DaemonResponse(ok: false, stdout: "", stderr: encodeErrorJSON(error.localizedDescription), exitCode: 1)
        }
        if let out = try? JSONEncoder().encode(resp) { writeAllToFD(clientFD, data: out) }
        Darwin.close(clientFD)
    }
}

// MARK: - Main

@main
struct LineCtl {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            fputs("\(usageText())\n", stderr)
            exit(1)
        }

        if cmd == "-h" || cmd == "--help" || cmd == "help" {
            print(usageText())
            return
        }

        // Route regular commands through the local Unix-socket daemon when running.
        if cmd != "daemon" {
            if let resp = sendToDaemon(args: args) {
                if !resp.stdout.isEmpty { print(resp.stdout) }
                if !resp.stderr.isEmpty { fputs("\(resp.stderr)\n", stderr) }
                exit(resp.exitCode)
            }
            if cmd == "daemon-stop" {
                print("{\"stopped\":false,\"note\":\"Daemon is not running\"}")
                return
            }
        }

        await MainActor.run {
            let nsApp = NSApplication.shared
            nsApp.setActivationPolicy(.prohibited)
            _ = CGMainDisplayID()
        }

        do {
            if cmd == "daemon" {
                try await runDaemon()
            } else {
                let output = try await executeCommand(args: args, runningInDaemon: false)
                print(output)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}
