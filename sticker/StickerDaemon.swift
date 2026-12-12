import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Data Models

struct StickerMessage: Identifiable, Equatable {
    let id = UUID()
    let role: Role
    var text: String
    var statusText: String?
    var imagePath: String? = nil

    enum Role {
        case user
        case assistant
    }
}

private let stickerThumbnailCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 32
    return cache
}()

private func loadCachedStickerThumbnail(_ path: String) -> NSImage? {
    let key = path as NSString
    if let cached = stickerThumbnailCache.object(forKey: key) {
        return cached
    }
    guard let img = NSImage(contentsOfFile: path) else { return nil }
    stickerThumbnailCache.setObject(img, forKey: key)
    return img
}

struct StickerOpenRequest {
    let prompt: String
    let context: String?
    let imagePath: String?
    let title: String?
    let x: Double?
    let y: Double?
    let anchorMode: String // "auto" | "free"
    let model: String
    let forceNew: Bool
    let targetTimestamp: Double?
    let targetText: String?
    let targetURL: String?
    let targetWindow: String?
    let targetApp: String?
}

// MARK: - AX Coordinate & Element Helpers

private func primaryScreenHeight() -> CGFloat {
    if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
        return primary.frame.height
    }
    return NSScreen.main?.frame.height ?? 900
}

/// Convert AX top-left rect to AppKit bottom-left rect.
private func axRectToAppKit(_ axRect: CGRect) -> CGRect {
    let h = primaryScreenHeight()
    return CGRect(
        x: axRect.origin.x,
        y: h - axRect.origin.y - axRect.height,
        width: axRect.width,
        height: axRect.height
    )
}

private func axCopyPosition(_ el: AXUIElement) -> CGPoint? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &val) == .success,
          let axVal = val, CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    return AXValueGetValue(axVal as! AXValue, .cgPoint, &pt) ? pt : nil
}

private func axCopySize(_ el: AXUIElement) -> CGSize? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &val) == .success,
          let axVal = val, CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
    var sz = CGSize.zero
    return AXValueGetValue(axVal as! AXValue, .cgSize, &sz) ? sz : nil
}

private func axCopyFrame(_ el: AXUIElement) -> CGRect? {
    guard let pos = axCopyPosition(el), let sz = axCopySize(el), sz.width > 0, sz.height > 0 else {
        return nil
    }
    return CGRect(origin: pos, size: sz)
}

/// Returns the element's AX frame even when Chromium/Electron clips an offscreen DOM node to width==0 or height==0.
/// Returns nil ONLY when the AXUIElement handle itself is invalid or no longer in the live AX tree.
private func axCopyElementRawFrame(_ el: AXUIElement) -> CGRect? {
    guard let pos = axCopyPosition(el), let sz = axCopySize(el), sz.width >= 0, sz.height >= 0 else {
        return nil
    }
    return CGRect(origin: pos, size: sz)
}

private func axCopyRole(_ el: AXUIElement) -> String? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &val) == .success else { return nil }
    return val as? String
}

private func axCopyParent(_ el: AXUIElement) -> AXUIElement? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &val) == .success,
          let p = val else { return nil }
    return (p as! AXUIElement)
}

private func axCopyString(_ el: AXUIElement, _ attr: String) -> String? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let v = val else {
        return nil
    }
    let raw: String?
    if let s = v as? String {
        raw = s
    } else if let u = v as? URL {
        raw = u.absoluteString
    } else if let ns = v as? NSAttributedString {
        raw = ns.string
    } else {
        raw = nil
    }
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

private func cleanAXSnippet(_ s: String, limit: Int) -> String {
    let lines = s
        .components(separatedBy: .newlines)
        .map { $0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
    var compact: [String] = []
    var prevEmpty = false
    for line in lines {
        if line.isEmpty {
            if !prevEmpty && !compact.isEmpty {
                compact.append("")
                prevEmpty = true
            }
        } else {
            compact.append(line)
            prevEmpty = false
        }
    }
    let joined = compact.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if joined.count <= limit { return joined }
    return String(joined.prefix(limit)) + "…"
}

private func isSensitiveAnchorTarget(bundleId: String, appName: String, windowTitle: String, focusedRole: String?) -> Bool {
    if focusedRole == "AXSecureTextField" { return true }
    let bid = bundleId.lowercased()
    let app = appName.lowercased()
    let sensitiveBundleTerms = [
        "com.1password", "com.agilebits", "com.apple.passwords",
        "com.apple.keychainaccess", "com.apple.securityagent",
        "bitwarden", "keepassxc", "dashlane", "lastpass",
    ]
    if sensitiveBundleTerms.contains(where: { bid.contains($0) }) { return true }
    if app == "passwords" || app == "密码" { return true }
    let sensitiveAppTerms = [
        "1password", "keychain access", "bitwarden",
        "keepassxc", "dashlane", "lastpass", "securityagent",
    ]
    if sensitiveAppTerms.contains(where: { app.contains($0) }) { return true }
    let sensitiveWinTerms = ["Incognito", "Private Browsing", "无痕", "隐私浏览"]
    if sensitiveWinTerms.contains(where: { windowTitle.localizedCaseInsensitiveContains($0) }) { return true }
    return false
}

private func harvestElementText(_ root: AXUIElement, windowHeight: CGFloat) -> (roleLabel: String, text: String) {
    let role = axCopyRole(root) ?? "AXElement"
    let subrole = axCopyString(root, kAXSubroleAttribute as String) ?? ""
    let roleLabel = subrole.isEmpty ? role : "\(role) / \(subrole)"

    // If root is a small leaf (e.g. a single text line inside a message card), climb 1–2 levels to harvest card text
    var harvestRoot = root
    if let r = axCopyFrame(root), r.height < 36 {
        var cur = root
        for _ in 0..<2 {
            guard let parent = axCopyParent(cur) else { break }
            let pRole = axCopyRole(parent) ?? ""
            if pRole == "AXWindow" || pRole == "AXScrollArea" || pRole == "AXWebArea" || pRole == "AXApplication" {
                break
            }
            if let pr = axCopyFrame(parent), pr.height < min(420, windowHeight * 0.48) {
                harvestRoot = parent
                cur = parent
            } else {
                break
            }
        }
    }

    var chunks: [String] = []
    var visited = 0
    let maxNodes = 48
    let maxDepth = 5
    var totalChars = 0

    func walk(_ el: AXUIElement, depth: Int) {
        if visited >= maxNodes || depth > maxDepth || totalChars >= 1800 { return }
        visited += 1
        let elRole = axCopyRole(el) ?? ""
        if elRole == "AXSecureTextField" { return }

        let attrs = [kAXTitleAttribute as String, kAXDescriptionAttribute as String, kAXValueAttribute as String]
        for attr in attrs {
            if let txt = axCopyString(el, attr), !txt.isEmpty {
                let isDup = chunks.contains(where: { $0 == txt || $0.contains(txt) })
                if !isDup {
                    chunks.append(txt)
                    totalChars += txt.count
                }
            }
        }

        if depth < maxDepth && visited < maxNodes && totalChars < 1800 {
            var kidsVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsVal) == .success,
               let kids = kidsVal as? [AXUIElement] {
                for kid in kids.prefix(24) {
                    if visited >= maxNodes || totalChars >= 1800 { break }
                    walk(kid, depth: depth + 1)
                }
            }
        }
    }

    walk(harvestRoot, depth: 0)
    return (roleLabel: roleLabel, text: cleanAXSnippet(chunks.joined(separator: "\n"), limit: 1600))
}

private func isSameAnchorPage(expected: String, live: String) -> Bool {
    if expected == live { return true }
    guard let eComp = URLComponents(string: expected),
          let lComp = URLComponents(string: live) else {
        return expected == live
    }
    if eComp.scheme?.lowercased() != lComp.scheme?.lowercased() { return false }
    if eComp.host?.lowercased() != lComp.host?.lowercased() { return false }
    if eComp.port != lComp.port { return false }
    let ePath = eComp.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let lPath = lComp.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if ePath != lPath { return false }
    // On root-path SPAs (e.g. http://localhost:3000/#section=...), the route lives in #fragment (or ?query if no fragment)
    if ePath.isEmpty {
        let eFrag = eComp.fragment ?? ""
        let lFrag = lComp.fragment ?? ""
        if !eFrag.isEmpty || !lFrag.isEmpty {
            return eFrag == lFrag
        }
        return (eComp.query ?? "") == (lComp.query ?? "")
    }
    return true
}

private func extractElementFingerprints(_ el: AXUIElement) -> (primary: String?, secondary: String?) {
    func collectSnippets(from root: AXUIElement, maxNodes: Int, maxDepth: Int) -> [String] {
        var found: [String] = []
        var visited = 0
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while !stack.isEmpty && visited < maxNodes && found.count < 2 {
            let (node, depth) = stack.removeLast()
            visited += 1
            if axCopyRole(node) == "AXSecureTextField" { continue }
            for attr in [kAXValueAttribute as String, kAXTitleAttribute as String, kAXDescriptionAttribute as String] {
                if let raw = axCopyString(node, attr) {
                    let line = raw
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.count >= 6 {
                        let snippet = String(line.prefix(48))
                        let isDup = found.contains(where: { $0 == snippet || $0.contains(snippet) || snippet.contains($0) })
                        if !isDup {
                            found.append(snippet)
                            if found.count >= 2 { break }
                        }
                    }
                }
            }
            if depth < maxDepth, visited < maxNodes, found.count < 2 {
                var kidsVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsVal) == .success,
                   let kids = kidsVal as? [AXUIElement] {
                    for kid in kids.prefix(16).reversed() {
                        stack.append((kid, depth + 1))
                    }
                }
            }
        }
        return found
    }

    var snippets = collectSnippets(from: el, maxNodes: 28, maxDepth: 4)
    if snippets.isEmpty {
        var cur: AXUIElement? = el
        for _ in 0..<2 {
            cur = cur.flatMap { axCopyParent($0) }
            guard let parent = cur else { break }
            let role = axCopyRole(parent) ?? ""
            let sub = axCopyString(parent, kAXSubroleAttribute as String) ?? ""
            if role == "AXWindow" || role == "AXScrollArea" || role == "AXWebArea" || sub.hasPrefix("AXLandmark") { break }
            snippets = collectSnippets(from: parent, maxNodes: 20, maxDepth: 2)
            if !snippets.isEmpty { break }
        }
    }
    return (
        primary: snippets.first,
        secondary: snippets.count >= 2 ? snippets[1] : nil
    )
}

private func axCopySelectedTextBounds(_ el: AXUIElement) -> CGRect? {
    var rangeVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeVal) == .success,
          let rVal = rangeVal else { return nil }
    var boundsVal: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(
        el,
        kAXBoundsForRangeParameterizedAttribute as CFString,
        rVal,
        &boundsVal
    ) == .success,
          let bVal = boundsVal, CFGetTypeID(bVal) == AXValueGetTypeID() else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(bVal as! AXValue, .cgRect, &rect), rect.width > 0, rect.height > 0 else {
        return nil
    }
    return rect
}

private struct CGWindowMatch {
    let windowID: CGWindowID
    let layer: Int
}

private struct CGWindowState {
    let frame: CGRect
    let isOnscreen: Bool
    let alpha: Double
}

private func resolveCGWindow(pid: pid_t, axFrame: CGRect) -> CGWindowMatch? {
    guard let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[String: Any]] else {
        return nil
    }
    var bestMatch: CGWindowMatch? = nil
    var bestDist = CGFloat.greatestFiniteMagnitude
    for info in list {
        guard (info[kCGWindowOwnerPID as String] as? Int32) == pid else { continue }
        let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
        guard layer >= 0 && layer < 100 else { continue }
        let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
        guard alpha > 0.05 else { continue }
        guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: boundsDict),
              r.width > 0, r.height > 0 else { continue }
        let dist = abs(r.minX - axFrame.minX)
            + abs(r.minY - axFrame.minY)
            + abs(r.width - axFrame.width)
            + abs(r.height - axFrame.height)
        // Tiny tie-breaker preferring layer == 0 when bounds are identical
        let score = dist + (layer == 0 ? 0.0 : 0.5)
        if score < bestDist, let num = info[kCGWindowNumber as String] as? UInt32 {
            bestDist = score
            bestMatch = CGWindowMatch(windowID: num, layer: layer)
        }
    }
    return bestDist < 40.0 ? bestMatch : nil
}

private func cgWindowState(_ wid: CGWindowID) -> CGWindowState? {
    guard wid != kCGNullWindowID,
          let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
          let info = list.first,
          let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: boundsDict),
          rect.width > 0, rect.height > 0 else {
        return nil
    }
    let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) == true
    let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
    return CGWindowState(frame: rect, isOnscreen: isOnscreen, alpha: alpha)
}

private func normalizedFingerprint(from raw: String?) -> String? {
    guard let raw else { return nil }
    let norm = raw
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard norm.count >= 4 else { return nil }
    return String(norm.prefix(48))
}

private func findWebAreaInWindow(_ winEl: AXUIElement) -> (element: AXUIElement?, url: String?) {
    var queue: [(AXUIElement, Int)] = [(winEl, 0)]
    var idx = 0
    var visited = 0
    var fallbackScroll: AXUIElement? = nil
    while idx < queue.count && visited < 48 {
        let (node, depth) = queue[idx]
        idx += 1
        visited += 1
        let role = axCopyRole(node) ?? ""
        if role == "AXWebArea" {
            let url = axCopyString(node, kAXURLAttribute as String)
            return (node, url)
        }
        if fallbackScroll == nil, role == "AXScrollArea", let r = axCopyFrame(node), r.width >= 60, r.height >= 40 {
            fallbackScroll = node
        }
        if depth < 6 && visited < 48 {
            var kidsVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsVal) == .success,
               let kids = kidsVal as? [AXUIElement] {
                for kid in kids.prefix(16) {
                    queue.append((kid, depth + 1))
                }
            }
        }
    }
    return (fallbackScroll, fallbackScroll.flatMap { axCopyString($0, kAXURLAttribute as String) })
}

private func findViewportAncestor(of startEl: AXUIElement, includeSelf: Bool) -> AXUIElement? {
    var cur: AXUIElement? = includeSelf ? startEl : axCopyParent(startEl)
    var hops = 0
    while let el = cur, hops < 26 {
        let role = axCopyRole(el) ?? ""
        if role == "AXWindow" || role == "AXApplication" { break }
        if (role == "AXScrollArea" || role == "AXWebArea"),
           let r = axCopyFrame(el), r.width >= 60, r.height >= 40 {
            return el
        }
        cur = axCopyParent(el)
        hops += 1
    }
    return nil
}

struct AXAnchorSnapshot {
    let pid: pid_t
    let appName: String
    let bundleId: String
    let window: AXUIElement
    let windowID: CGWindowID
    let windowLayer: Int
    let windowTitle: String
    let windowAxFrame: CGRect
    let windowFrameAppKit: CGRect
    let anchorDocURL: String?
    let explicitWindowFilter: String?
    let selectedText: String?
    let element: AXUIElement?
    let hasDeferredSubElement: Bool
    let elementInitialAxFrame: CGRect?
    let elementRole: String?
    let elementSubrole: String?
    let elementTextFingerprint: String?
    let elementSecondaryFingerprint: String?
    let viewportElement: AXUIElement?
    let isSensitive: Bool
    let anchorRectAppKit: CGRect
    let autoContext: String
}

private func promoteToSemanticBlock(
    leaf: AXUIElement,
    leafRect: CGRect,
    winAxFrame: CGRect
) -> (element: AXUIElement, rect: CGRect) {
    let maxBlockH = min(560.0, winAxFrame.height * 0.68)
    let maxGroupH = min(460.0, winAxFrame.height * 0.60)
    var bestEl = leaf
    var bestRect = leafRect
    var bestPriority = 0 // 0 = leaf, 1 = first enclosing AXGroup block, 2 = semantic article/row/cell

    var cur: AXUIElement? = leaf
    for _ in 0..<7 {
        cur = cur.flatMap { axCopyParent($0) }
        guard let parent = cur else { break }
        let role = axCopyRole(parent) ?? ""
        if role == "AXWindow" || role == "AXScrollArea" || role == "AXWebArea" || role == "AXApplication"
            || role == "AXSheet" || role == "AXPopover" || role == "AXMenu" || role == "AXDialog" {
            break
        }
        let subrole = axCopyString(parent, kAXSubroleAttribute as String) ?? ""
        // Never promote into page-level layout landmarks, tab panels, or modal dialogs
        if subrole.hasPrefix("AXLandmark") || subrole == "AXTabPanel" || subrole == "AXDialog" || subrole == "AXSystemDialog" {
            break
        }
        guard let pr = axCopyFrame(parent) else { continue }
        if pr.height >= maxBlockH || (pr.width >= winAxFrame.width * 0.92 && pr.height >= winAxFrame.height * 0.60) {
            break
        }
        let isSemanticCard = (subrole == "AXDocumentArticle" || subrole == "AXApplicationGroup" || role == "AXRow" || role == "AXCell")
        if isSemanticCard && pr.height >= 36 && pr.height <= maxBlockH {
            bestEl = parent
            bestRect = pr
            bestPriority = 2
            if subrole == "AXDocumentArticle" && pr.height >= 80 {
                break
            }
        } else if bestPriority == 0 && role == "AXGroup" && pr.height >= 40 && pr.height <= maxGroupH {
            bestEl = parent
            bestRect = pr
            bestPriority = 1
        }
    }
    return (bestEl, bestRect)
}

private func buildAXAnchorSnapshot(
    pid: pid_t,
    appName: String,
    bundleId: String,
    appEl: AXUIElement,
    windowEl: AXUIElement,
    winAxFrame: CGRect,
    winID: CGWindowID,
    winLayer: Int,
    probeAx: CGPoint,
    pointerAppKit: CGPoint,
    allowFocusedFallback: Bool
) -> AXAnchorSnapshot {
    let winAppKit = axRectToAppKit(winAxFrame)

    var focusedEl: AXUIElement? = nil
    if allowFocusedFallback {
        var focusVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusVal) == .success,
           let fVal = focusVal {
            focusedEl = (fVal as! AXUIElement)
        }
    }

    var effectiveProbeAx = probeAx
    var anchorAppKit: CGRect? = nil
    if let fEl = focusedEl, let selAx = axCopySelectedTextBounds(fEl) {
        anchorAppKit = axRectToAppKit(selAx)
        effectiveProbeAx = CGPoint(x: selAx.midX, y: selAx.midY)
    }

    func isSubElementCandidate(_ r: CGRect) -> Bool {
        winAxFrame.height > 80
            && r.width >= 20 && r.height >= 12
            && (r.height < winAxFrame.height * 0.75 || r.width < winAxFrame.width * 0.75)
    }

    var chosenEl: AXUIElement? = nil
    var chosenElAx: CGRect? = nil
    var leafRectForPlacement: CGRect? = nil
    var rawHitEl: AXUIElement? = nil

    // Priority 1: hit-test at selection center or pointer coordinates, then promote inline spans to semantic blocks
    if winAxFrame.contains(effectiveProbeAx) {
        var hitEl: AXUIElement?
        if AXUIElementCopyElementAtPosition(appEl, Float(effectiveProbeAx.x), Float(effectiveProbeAx.y), &hitEl) == .success,
           var cur = hitEl {
            rawHitEl = cur
            for _ in 0..<6 {
                let role = axCopyRole(cur) ?? ""
                if role == "AXWindow" || role == "AXScrollArea" || role == "AXWebArea" || role == "AXApplication" {
                    break
                }
                if let r = axCopyFrame(cur), r.width >= 20, r.height >= 12 {
                    if isSubElementCandidate(r) {
                        leafRectForPlacement = r
                        let promoted = promoteToSemanticBlock(leaf: cur, leafRect: r, winAxFrame: winAxFrame)
                        chosenEl = promoted.element
                        chosenElAx = promoted.rect
                    }
                    break
                }
                guard let parent = axCopyParent(cur) else { break }
                cur = parent
            }
        }
    }

    // Priority 2: fall back to focused UI element if it is a genuine sub-component
    if chosenEl == nil, let fEl = focusedEl, let r = axCopyFrame(fEl), isSubElementCandidate(r) {
        leafRectForPlacement = r
        let promoted = promoteToSemanticBlock(leaf: fEl, leafRect: r, winAxFrame: winAxFrame)
        chosenEl = promoted.element
        chosenElAx = promoted.rect
    }

    // Determine initial sticker anchor rect (use pointer for wide blocks so sticker opens near cursor)
    if anchorAppKit == nil {
        if let r = leafRectForPlacement ?? chosenElAx, r.width <= 420 {
            anchorAppKit = axRectToAppKit(r)
        } else {
            anchorAppKit = CGRect(x: pointerAppKit.x, y: pointerAppKit.y, width: 1, height: 1)
        }
    }

    // Locate innermost valid scroll viewport ancestor (AXScrollArea / AXWebArea) for scroll-out visibility clipping
    var viewportEl: AXUIElement? = nil
    if let startEl = chosenEl ?? rawHitEl {
        viewportEl = findViewportAncestor(of: startEl, includeSelf: chosenEl == nil)
    }

    // Harvest structured AX context from the anchored window & UI component (with privacy filtering)
    let winTitle = axCopyString(windowEl, kAXTitleAttribute as String) ?? ""
    let focusedRole = focusedEl.flatMap { axCopyRole($0) }
    let sensitive = isSensitiveAnchorTarget(
        bundleId: bundleId,
        appName: appName,
        windowTitle: winTitle,
        focusedRole: focusedRole
    )

    var capturedDocURL: String? = nil
    var capturedSelectedText: String? = nil
    var ctxLines: [String] = []
    ctxLines.append("anchor_state: \(chosenEl != nil ? "anchored to UI component (follows window & scroll)" : "anchored to window")")
    ctxLines.append("app: \(bundleId.isEmpty ? appName : "\(appName) (\(bundleId))")")
    if !sensitive {
        if !winTitle.isEmpty {
            ctxLines.append("window: \(cleanAXSnippet(winTitle, limit: 220))")
        }
        var docURL = axCopyString(windowEl, kAXDocumentAttribute as String)
            ?? viewportEl.flatMap { axCopyString($0, kAXURLAttribute as String) }
        if docURL == nil {
            let web = findWebAreaInWindow(windowEl)
            if viewportEl == nil { viewportEl = web.element }
            docURL = web.url
        }
        if let u = docURL, !u.isEmpty {
            capturedDocURL = u
            ctxLines.append("url: \(u)")
        }
        let selText = focusedEl.flatMap { axCopyString($0, kAXSelectedTextAttribute as String) }
            ?? chosenEl.flatMap { axCopyString($0, kAXSelectedTextAttribute as String) }
        if let sel = selText, !sel.isEmpty {
            let cleanSel = cleanAXSnippet(sel, limit: 1200)
            capturedSelectedText = cleanSel
            ctxLines.append("selected_text: \(cleanSel)")
        }
        if let sub = chosenEl {
            let harvested = harvestElementText(sub, windowHeight: winAxFrame.height)
            ctxLines.append("anchored_component: [\(harvested.roleLabel)]")
            if !harvested.text.isEmpty {
                ctxLines.append("anchored_component_text:\n\(harvested.text)")
            }
        } else if let fEl = focusedEl {
            let fVal = axCopyString(fEl, kAXValueAttribute as String) ?? axCopyString(fEl, kAXTitleAttribute as String)
            if let fVal, !fVal.isEmpty {
                ctxLines.append("focused_text:\n\(cleanAXSnippet(fVal, limit: 600))")
            }
        }
    }

    var primaryFP: String? = nil
    var secondaryFP: String? = nil
    var elRole: String? = nil
    var elSubrole: String? = nil
    if !sensitive, let sub = chosenEl {
        let fps = extractElementFingerprints(sub)
        primaryFP = fps.primary
        secondaryFP = fps.secondary
        elRole = axCopyRole(sub)
        elSubrole = axCopyString(sub, kAXSubroleAttribute as String)
    }
    if primaryFP == nil, !sensitive, let sel = capturedSelectedText {
        primaryFP = normalizedFingerprint(from: sel)
    }

    return AXAnchorSnapshot(
        pid: pid,
        appName: appName,
        bundleId: bundleId,
        window: windowEl,
        windowID: winID,
        windowLayer: winLayer,
        windowTitle: cleanAXSnippet(winTitle, limit: 220),
        windowAxFrame: winAxFrame,
        windowFrameAppKit: winAppKit,
        anchorDocURL: capturedDocURL,
        explicitWindowFilter: nil,
        selectedText: capturedSelectedText,
        element: chosenEl,
        hasDeferredSubElement: false,
        elementInitialAxFrame: chosenElAx,
        elementRole: elRole,
        elementSubrole: elSubrole,
        elementTextFingerprint: primaryFP,
        elementSecondaryFingerprint: secondaryFP,
        viewportElement: viewportEl,
        isSensitive: sensitive,
        anchorRectAppKit: anchorAppKit!,
        autoContext: ctxLines.joined(separator: "\n")
    )
}

private func wakeElectronAXIfNeeded(_ appEl: AXUIElement) {
    var manualVal: CFTypeRef?
    let manualEnabled = (AXUIElementCopyAttributeValue(appEl, "AXManualAccessibility" as CFString, &manualVal) == .success)
        && ((manualVal as? Bool) == true || (manualVal as? NSNumber)?.boolValue == true)
    if !manualEnabled {
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
}

private func createTimedAXApplication(_ pid: pid_t) -> AXUIElement {
    let appEl = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appEl, 0.25)
    return appEl
}

private func captureFrontmostAXAnchor(reqX: Double?, reqY: Double?, wakeElectron: Bool = true) -> AXAnchorSnapshot? {
    guard AXIsProcessTrusted() else { return nil }
    guard let front = NSWorkspace.shared.frontmostApplication,
          !isSelfOrHelperProcess(pid: front.processIdentifier, ownerName: front.localizedName) else { return nil }

    let pid = front.processIdentifier
    let appName = front.localizedName ?? "App"
    let bundleId = front.bundleIdentifier ?? ""
    let appEl = createTimedAXApplication(pid)
    if wakeElectron {
        wakeElectronAXIfNeeded(appEl)
    }

    var winVal: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
          let wVal = winVal else { return nil }
    let windowEl = wVal as! AXUIElement
    guard let winAxFrame = axCopyFrame(windowEl) else { return nil }
    let match = resolveCGWindow(pid: pid, axFrame: winAxFrame)
    let winID = match?.windowID ?? kCGNullWindowID
    let winLayer = match?.layer ?? 0

    let mouseAppKit = NSEvent.mouseLocation
    let probeAx = (reqX != nil && reqY != nil)
        ? CGPoint(x: CGFloat(reqX!), y: CGFloat(reqY!))
        : CGPoint(x: mouseAppKit.x, y: primaryScreenHeight() - mouseAppKit.y)

    return buildAXAnchorSnapshot(
        pid: pid,
        appName: appName,
        bundleId: bundleId,
        appEl: appEl,
        windowEl: windowEl,
        winAxFrame: winAxFrame,
        winID: winID,
        winLayer: winLayer,
        probeAx: probeAx,
        pointerAppKit: mouseAppKit,
        allowFocusedFallback: true
    )
}

private func isSelfOrHelperProcess(pid: pid_t, ownerName: String?) -> Bool {
    if pid == getpid() { return true }
    if let appBid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
        if let myBid = Bundle.main.bundleIdentifier, appBid == myBid {
            return true
        }
        if appBid == "dev.agysense.sticker" || appBid == "dev.rin.agy-sense" {
            return true
        }
    }
    if ownerName == "agy-sticker" || ownerName == "AgySticker"
        || ownerName == "AgySense" || ownerName == "agy-screen" || ownerName == "agy-ptt" {
        return true
    }
    return false
}

/// Finds the topmost solid (non-click-through) target window under dropAx.
/// Uses macOS system-wide AX hit-testing first so click-through overlays (like AgySense's border glow,
/// screen dimmers, or HUDs with ignoresMouseEvents=true) are pierced natively by WindowServer!
private func findWindowUnderPoint(_ dropAx: CGPoint) -> (pid: pid_t, wid: CGWindowID, layer: Int, frame: CGRect)? {
    guard let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements],
        kCGNullWindowID
    ) as? [[String: Any]] else {
        return nil
    }

    var preferredSolidPid: pid_t? = nil
    let sysWide = AXUIElementCreateSystemWide()
    var sysHit: AXUIElement?
    if AXUIElementCopyElementAtPosition(sysWide, Float(dropAx.x), Float(dropAx.y), &sysHit) == .success,
       let hit = sysHit {
        var hitPid: pid_t = 0
        if AXUIElementGetPid(hit, &hitPid) == .success, hitPid > 0 {
            if isSelfOrHelperProcess(pid: hitPid, ownerName: nil) {
                return nil // Pointer is over our own sticker panel; don't rebind to self
            }
            preferredSolidPid = hitPid
        }
    }

    func matchInList(onlyPid: pid_t?) -> (pid: pid_t, wid: CGWindowID, layer: Int, frame: CGRect)? {
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            let ownerName = info[kCGWindowOwnerName as String] as? String
            if isSelfOrHelperProcess(pid: ownerPid, ownerName: ownerName) { continue }
            if let target = onlyPid, ownerPid != target { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            // Exclude status/menubar/overlay layers (kCGStatusWindowLevel == 25); allow normal (0) & floating panels (< 20)
            guard layer >= 0 && layer < 20 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.05 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: boundsDict),
                  r.width > 40, r.height > 40, r.contains(dropAx) else { continue }
            let wid = (info[kCGWindowNumber as String] as? UInt32) ?? kCGNullWindowID
            return (pid: ownerPid, wid: wid, layer: layer, frame: r)
        }
        return nil
    }

    if let solidPid = preferredSolidPid, let m = matchInList(onlyPid: solidPid) {
        return m
    }
    return matchInList(onlyPid: nil)
}

private func resolveAXWindow(appEl: AXUIElement, matchingBounds target: CGRect) -> AXUIElement? {
    var winsVal: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsVal) == .success,
       let wins = winsVal as? [AXUIElement], !wins.isEmpty {
        var bestWin: AXUIElement? = nil
        var bestDist = CGFloat.greatestFiniteMagnitude
        for w in wins {
            guard let r = axCopyFrame(w) else { continue }
            let d = abs(r.minX - target.minX) + abs(r.minY - target.minY)
                + abs(r.width - target.width) + abs(r.height - target.height)
            if d < bestDist {
                bestDist = d
                bestWin = w
            }
        }
        if let bestWin { return bestWin }
    }
    var fallback: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &fallback) == .success, let f = fallback {
        return (f as! AXUIElement)
    }
    if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &fallback) == .success, let f = fallback {
        return (f as! AXUIElement)
    }
    return nil
}

private func previewTargetRectAtDropPoint(_ dropAppKit: CGPoint) -> CGRect? {
    guard AXIsProcessTrusted() else { return nil }
    let dropAx = CGPoint(x: dropAppKit.x, y: primaryScreenHeight() - dropAppKit.y)
    guard let hitWin = findWindowUnderPoint(dropAx) else { return nil }
    let appEl = createTimedAXApplication(hitWin.pid)
    wakeElectronAXIfNeeded(appEl)

    var hitEl: AXUIElement?
    if AXUIElementCopyElementAtPosition(appEl, Float(dropAx.x), Float(dropAx.y), &hitEl) == .success,
       var cur = hitEl {
        for _ in 0..<6 {
            let role = axCopyRole(cur) ?? ""
            if role == "AXWindow" || role == "AXScrollArea" || role == "AXWebArea" || role == "AXApplication" {
                break
            }
            if let r = axCopyFrame(cur), r.width >= 20, r.height >= 12 {
                if hitWin.frame.height > 80 && (r.height < hitWin.frame.height * 0.75 || r.width < hitWin.frame.width * 0.75) {
                    let promoted = promoteToSemanticBlock(leaf: cur, leafRect: r, winAxFrame: hitWin.frame)
                    return axRectToAppKit(promoted.rect)
                }
                break
            }
            guard let parent = axCopyParent(cur) else { break }
            cur = parent
        }
    }
    return axRectToAppKit(hitWin.frame)
}

private func captureAXAnchorAtDropPoint(_ dropAppKit: CGPoint) -> AXAnchorSnapshot? {
    guard AXIsProcessTrusted() else { return nil }
    let dropAx = CGPoint(x: dropAppKit.x, y: primaryScreenHeight() - dropAppKit.y)
    guard let hitWin = findWindowUnderPoint(dropAx) else { return nil }
    let appEl = createTimedAXApplication(hitWin.pid)
    wakeElectronAXIfNeeded(appEl)
    guard let windowEl = resolveAXWindow(appEl: appEl, matchingBounds: hitWin.frame) else { return nil }
    let runningApp = NSRunningApplication(processIdentifier: hitWin.pid)
    let appName = runningApp?.localizedName ?? "App"
    let bundleId = runningApp?.bundleIdentifier ?? ""
    let winAxFrame = axCopyFrame(windowEl) ?? hitWin.frame

    return buildAXAnchorSnapshot(
        pid: hitWin.pid,
        appName: appName,
        bundleId: bundleId,
        appEl: appEl,
        windowEl: windowEl,
        winAxFrame: winAxFrame,
        winID: hitWin.wid,
        winLayer: hitWin.layer,
        probeAx: dropAx,
        pointerAppKit: dropAppKit,
        allowFocusedFallback: false
    )
}

// MARK: - AX Anchor Tracker

private func axAnchorObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let tracker = Unmanaged<AXAnchorTracker>.fromOpaque(refcon).takeUnretainedValue()
    let notif = notification as String
    DispatchQueue.main.async {
        tracker.handleAXNotification(notif)
    }
}

final class AXAnchorTracker: NSObject {
    let pid: pid_t
    let appName: String
    private let window: AXUIElement
    private let windowID: CGWindowID
    private let windowLayer: Int
    private let anchorDocURL: String?
    private let explicitWindowFilter: String?
    private var element: AXUIElement?
    private var isDeferredElementPending: Bool
    private let elementRole: String?
    private let elementSubrole: String?
    private let elementTextFingerprint: String?
    private let elementSecondaryFingerprint: String?
    private var viewportElement: AXUIElement?
    private var initialElementSize: CGSize?
    private var lastUnclippedElementHeight: CGFloat = 0
    private var lastUnclippedElementTopLeftAx: CGPoint?
    private var observer: AXObserver?
    private var lastWindowAxFrame: CGRect
    private var relOffsetFromWindowTopLeft: CGPoint // sticker origin - window top-left (AppKit)
    private var elementRelOffsetFromTopLeft: CGPoint? // sticker origin - element top-left (AppKit)
    private var workspaceTokens: [NSObjectProtocol] = []
    private var globalEventMonitor: Any?
    private var displayLink: CADisplayLink?
    private var idleTimer: Timer?
    private var isMouseDraggingCandidate = false
    private var isUserDraggingSticker = false
    private var isMiniaturized = false
    private var isOffAnchorPage = false
    private var isElementScrolledOut = false
    private var lastVisibleState = true
    private var highRateUntil: CFTimeInterval = 0
    private var lastWindowMoveTime: CFTimeInterval = 0
    private var lastElementPollTime: CFTimeInterval = 0
    private var lastReacquireAttemptTime: CFTimeInterval = 0
    private var lastHiddenScrollCheckTime: CFTimeInterval = 0
    private var lastDisplayTickTime: CFTimeInterval = 0
    private weak var hostPanel: NSPanel?
    private let shouldPreventScrollHide: () -> Bool
    private var springPos: CGPoint
    private var springVel: CGPoint = .zero
    private var targetOrigin: CGPoint
    private let springOmega: CGFloat = 32.0
    private let clampOriginFn: (CGPoint) -> CGPoint
    private var detached = false

    var hasActiveSubElement: Bool { element != nil || isDeferredElementPending }
    var isAnchorCurrentlyVisible: Bool { lastVisibleState }
    var onMove: ((CGPoint) -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?
    var onWindowDestroyed: (() -> Void)?

    init(
        snapshot: AXAnchorSnapshot,
        initialStickerOrigin: CGPoint,
        hostPanel: NSPanel,
        clampOrigin: @escaping (CGPoint) -> CGPoint,
        shouldPreventScrollHide: @escaping () -> Bool
    ) {
        self.pid = snapshot.pid
        self.appName = snapshot.appName
        self.window = snapshot.window
        self.windowID = snapshot.windowID
        self.windowLayer = snapshot.windowLayer
        self.anchorDocURL = snapshot.anchorDocURL
        self.explicitWindowFilter = snapshot.explicitWindowFilter
        self.element = snapshot.element
        self.isDeferredElementPending = (snapshot.element == nil && snapshot.hasDeferredSubElement)
        self.elementRole = snapshot.elementRole
        self.elementSubrole = snapshot.elementSubrole
        self.elementTextFingerprint = snapshot.elementTextFingerprint
        self.elementSecondaryFingerprint = snapshot.elementSecondaryFingerprint
        self.viewportElement = snapshot.viewportElement
        self.lastWindowAxFrame = snapshot.windowAxFrame
        self.hostPanel = hostPanel
        self.clampOriginFn = clampOrigin
        self.shouldPreventScrollHide = shouldPreventScrollHide
        self.springPos = initialStickerOrigin
        self.targetOrigin = initialStickerOrigin
        let winTopLeftAppKit = CGPoint(x: snapshot.windowFrameAppKit.minX, y: snapshot.windowFrameAppKit.maxY)
        self.relOffsetFromWindowTopLeft = CGPoint(
            x: initialStickerOrigin.x - winTopLeftAppKit.x,
            y: initialStickerOrigin.y - winTopLeftAppKit.y
        )
        let resolvedElAx: CGRect? = snapshot.element != nil
            ? (snapshot.elementInitialAxFrame ?? snapshot.element.flatMap { axCopyFrame($0) })
            : nil
        if let elAx = resolvedElAx {
            self.initialElementSize = elAx.size
            self.lastUnclippedElementHeight = elAx.height
            self.lastUnclippedElementTopLeftAx = elAx.origin
            let elTopLeftAppKit = CGPoint(x: elAx.minX, y: primaryScreenHeight() - elAx.minY)
            self.elementRelOffsetFromTopLeft = CGPoint(
                x: initialStickerOrigin.x - elTopLeftAppKit.x,
                y: initialStickerOrigin.y - elTopLeftAppKit.y
            )
        } else if self.isDeferredElementPending {
            let initSz = snapshot.elementInitialAxFrame?.size ?? CGSize(width: 240, height: 44)
            self.initialElementSize = initSz
            self.lastUnclippedElementHeight = initSz.height
            self.isElementScrolledOut = true
        }
        super.init()
        updateAnchorPageMatch(notify: false)
        self.lastVisibleState = computeShouldBeVisible()
        startObserving(hostPanel: hostPanel)
    }

    deinit {
        detach()
    }

    func detach() {
        guard !detached else { return }
        detached = true
        displayLink?.invalidate()
        displayLink = nil
        idleTimer?.invalidate()
        idleTimer = nil
        if let mon = globalEventMonitor {
            NSEvent.removeMonitor(mon)
            globalEventMonitor = nil
        }
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = nil
        }
        let nc = NSWorkspace.shared.notificationCenter
        for t in workspaceTokens { nc.removeObserver(t) }
        workspaceTokens.removeAll()
    }

    func handleUserRepositionedSticker(to newOrigin: CGPoint) {
        guard !detached else { return }
        isUserDraggingSticker = true
        springPos = newOrigin
        springVel = .zero
        targetOrigin = newOrigin

        let winAppKit = axRectToAppKit(lastWindowAxFrame)
        relOffsetFromWindowTopLeft = CGPoint(
            x: newOrigin.x - winAppKit.minX,
            y: newOrigin.y - winAppKit.maxY
        )
        if let elTopLeftAx = lastUnclippedElementTopLeftAx {
            let elTopLeftAppKit = CGPoint(x: elTopLeftAx.x, y: primaryScreenHeight() - elTopLeftAx.y)
            elementRelOffsetFromTopLeft = CGPoint(
                x: newOrigin.x - elTopLeftAppKit.x,
                y: newOrigin.y - elTopLeftAppKit.y
            )
        }
    }

    private func startObserving(hostPanel: NSPanel) {
        var obs: AXObserver?
        if AXObserverCreate(pid, axAnchorObserverCallback, &obs) == .success, let obs {
            self.observer = obs
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let notifs = [
                kAXMovedNotification,
                kAXResizedNotification,
                kAXTitleChangedNotification,
                kAXWindowMiniaturizedNotification,
                kAXWindowDeminiaturizedNotification,
                kAXUIElementDestroyedNotification,
            ]
            for n in notifs {
                AXObserverAddNotification(obs, window, n as CFString, refcon)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }

        let nc = NSWorkspace.shared.notificationCenter
        let workspaceNotifs: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        for name in workspaceNotifs {
            workspaceTokens.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    guard let self, !self.detached else { return }
                    self.syncVisibility()
                    self.boostRefreshRate(linger: 0.45)
                }
            )
        }

        // Adaptive VSync DisplayLink (paused when idle -> 0% overhead; 60–120Hz ProMotion during drags/motion/spring)
        let dl = hostPanel.displayLink(target: self, selector: #selector(onDisplayLinkTick(_:)))
        dl.isPaused = true
        dl.add(to: .main, forMode: .common)
        self.displayLink = dl

        // Passive global monitor for drag start/end & trackpad scroll (fires only for other apps)
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .scrollWheel]
        ) { [weak self] event in
            guard let self, !self.detached else { return }
            let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            switch event.type {
            case .leftMouseDown:
                let nearWindow = axRectToAppKit(self.lastWindowAxFrame)
                    .insetBy(dx: -24, dy: -24)
                    .contains(NSEvent.mouseLocation)
                if frontPid == self.pid || nearWindow {
                    self.isMouseDraggingCandidate = true
                    self.boostRefreshRate(linger: 0.35)
                }
            case .leftMouseUp:
                if self.isMouseDraggingCandidate || frontPid == self.pid {
                    self.isMouseDraggingCandidate = false
                    self.boostRefreshRate(linger: 0.30)
                }
            case .scrollWheel:
                if self.hasActiveSubElement && frontPid == self.pid {
                    if self.lastVisibleState {
                        self.boostRefreshRate(linger: 0.30)
                    } else {
                        // NSWindow.displayLink suspends while ordered out; poll directly at ~25Hz so scroll-back restores instantly!
                        let now = CACurrentMediaTime()
                        if now - self.lastHiddenScrollCheckTime >= 0.04 {
                            self.lastHiddenScrollCheckTime = now
                            _ = self.pollElementPosition(currentWinAx: self.lastWindowAxFrame, isActivelyScrolling: true)
                        }
                    }
                }
            default:
                break
            }
        }

        // Low-frequency idle check (~5 Hz); NEVER skip while panel is hidden (prevents displayLink/orderOut deadlock)
        let timer = Timer(timeInterval: 0.20, repeats: true) { [weak self] _ in
            guard let self, !self.detached else { return }
            if self.isUserDraggingSticker && (NSEvent.pressedMouseButtons & 1) == 0 {
                self.isUserDraggingSticker = false
            }
            let panelHidden = (self.hostPanel?.isVisible != true) || !self.lastVisibleState
            guard panelHidden || (self.displayLink?.isPaused != false) else { return }
            self.updateAnchorPageMatch()
            self.syncVisibility()
            if self.hasActiveSubElement && !self.isOffAnchorPage {
                _ = self.pollElementPosition(currentWinAx: self.lastWindowAxFrame, isActivelyScrolling: false)
            }
            guard self.lastVisibleState, !self.isUserDraggingSticker else { return }
            _ = self.syncWindowPosition()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.idleTimer = timer
    }

    func refreshVisibility() {
        syncVisibility()
    }

    private func boostRefreshRate(linger: CFTimeInterval) {
        guard !detached else { return }
        guard lastVisibleState, hostPanel?.isVisible == true else { return }
        highRateUntil = max(highRateUntil, CACurrentMediaTime() + linger)
        if displayLink?.isPaused == true {
            lastDisplayTickTime = CACurrentMediaTime()
            displayLink?.isPaused = false
        }
    }

    private func setTargetOrigin(_ rawOrigin: CGPoint, teleport: Bool = false) {
        let clamped = clampOriginFn(rawOrigin)
        targetOrigin = clamped
        if teleport || !lastVisibleState {
            springPos = clamped
            springVel = .zero
            onMove?(clamped)
        } else if displayLink?.isPaused == true && hostPanel?.isVisible == true {
            lastDisplayTickTime = CACurrentMediaTime()
            displayLink?.isPaused = false
        }
    }

    private func updateAnchorPageMatch(notify: Bool = true) {
        guard !detached else { return }
        var offByURL = false
        if let expectedURL = anchorDocURL, !expectedURL.isEmpty {
            let liveURL = axCopyString(window, kAXDocumentAttribute as String)
                ?? viewportElement.flatMap { axCopyString($0, kAXURLAttribute as String) }
                ?? findWebAreaInWindow(window).url
            if let liveURL, !liveURL.isEmpty {
                offByURL = !isSameAnchorPage(expected: expectedURL, live: liveURL)
            } else {
                offByURL = isOffAnchorPage
            }
        }
        var offByWin = false
        if let wf = explicitWindowFilter, !wf.isEmpty {
            let liveTitle = axCopyString(window, kAXTitleAttribute as String) ?? ""
            if !liveTitle.isEmpty {
                offByWin = !liveTitle.localizedCaseInsensitiveContains(wf)
            } else {
                offByWin = isOffAnchorPage
            }
        }
        let offPage = offByURL || offByWin
        if offPage != isOffAnchorPage {
            isOffAnchorPage = offPage
            if notify {
                syncVisibility()
            }
        }
    }

    private func computeShouldBeVisible() -> Bool {
        let effectiveScrolledOut = isElementScrolledOut && !(lastVisibleState && shouldPreventScrollHide())
        var shouldBeVisible = !isMiniaturized && !isOffAnchorPage && !effectiveScrolledOut
        if shouldBeVisible && windowID != kCGNullWindowID {
            if let state = cgWindowState(windowID) {
                // Catches iTerm2 Hotkey Window (alpha == 0 and/or isOnscreen == false), Spaces switches, orderOut panels
                if !state.isOnscreen || state.alpha < 0.05 {
                    shouldBeVisible = false
                }
            } else {
                shouldBeVisible = false
            }
        }
        if shouldBeVisible && windowLayer == 0 {
            let activePid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
            if activePid != pid && activePid != getpid() {
                shouldBeVisible = false
            }
        }
        return shouldBeVisible
    }

    private func syncVisibility() {
        guard !detached else { return }
        let shouldBeVisible = computeShouldBeVisible()
        if shouldBeVisible != lastVisibleState {
            lastVisibleState = shouldBeVisible
            if shouldBeVisible {
                snapToCurrentAnchorOffset()
            } else {
                // Pause displayLink before orderOut so it never sticks at isPaused == false while suspended!
                displayLink?.isPaused = true
                lastDisplayTickTime = 0
            }
            onVisibilityChange?(shouldBeVisible)
        }
    }

    private func snapToCurrentAnchorOffset() {
        if windowID != kCGNullWindowID, let state = cgWindowState(windowID), state.isOnscreen, state.alpha >= 0.05 {
            lastWindowAxFrame = state.frame
        } else if let f = axCopyFrame(window) {
            lastWindowAxFrame = f
        }
        let winAppKit = axRectToAppKit(lastWindowAxFrame)
        let snapped = CGPoint(
            x: winAppKit.minX + relOffsetFromWindowTopLeft.x,
            y: winAppKit.maxY + relOffsetFromWindowTopLeft.y
        )
        setTargetOrigin(snapped, teleport: true)
    }

    @discardableResult
    private func syncWindowPosition(teleport: Bool = false) -> Bool {
        let winAx: CGRect
        if windowID != kCGNullWindowID {
            guard let state = cgWindowState(windowID), state.isOnscreen, state.alpha >= 0.05 else {
                return false
            }
            winAx = state.frame
        } else {
            guard let f = axCopyFrame(window) else { return false }
            winAx = f
        }
        let changed = abs(winAx.origin.x - lastWindowAxFrame.origin.x) > 0.1
            || abs(winAx.origin.y - lastWindowAxFrame.origin.y) > 0.1
            || abs(winAx.size.width - lastWindowAxFrame.size.width) > 0.1
            || abs(winAx.size.height - lastWindowAxFrame.size.height) > 0.1
        guard changed else { return false }
        lastWindowAxFrame = winAx
        lastWindowMoveTime = CACurrentMediaTime()
        let winAppKit = axRectToAppKit(winAx)
        let newOrigin = CGPoint(
            x: winAppKit.minX + relOffsetFromWindowTopLeft.x,
            y: winAppKit.maxY + relOffsetFromWindowTopLeft.y
        )
        if !isUserDraggingSticker {
            setTargetOrigin(newOrigin, teleport: teleport)
        }
        return true
    }

    @objc private func onDisplayLinkTick(_ link: CADisplayLink) {
        guard !detached else {
            link.isPaused = true
            return
        }
        let leftDown = (NSEvent.pressedMouseButtons & 1) != 0
        if !leftDown {
            isMouseDraggingCandidate = false
            isUserDraggingSticker = false
        }
        let now = CACurrentMediaTime()
        syncVisibility()

        if !isUserDraggingSticker {
            if lastVisibleState && syncWindowPosition() {
                highRateUntil = max(highRateUntil, now + 0.25)
            } else if hasActiveSubElement,
                      now - lastElementPollTime >= 0.033,
                      now - lastWindowMoveTime >= 0.18,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                lastElementPollTime = now
                if pollElementPosition(currentWinAx: lastWindowAxFrame, isActivelyScrolling: true) {
                    highRateUntil = max(highRateUntil, now + 0.20)
                }
            }

            if lastVisibleState {
                // Analytical critically-damped 2D spring (unconditionally stable, zero overshoot)
                let rawDt = lastDisplayTickTime > 0 ? (now - lastDisplayTickTime) : (1.0 / 120.0)
                lastDisplayTickTime = now
                let dt = CGFloat(min(max(rawDt, 1.0 / 240.0), 1.0 / 20.0))
                let w = springOmega
                let e = exp(-w * dt)

                let dx = springPos.x - targetOrigin.x
                let tx = (springVel.x + w * dx) * dt
                springPos.x = targetOrigin.x + (dx + tx) * e
                springVel.x = (springVel.x - w * tx) * e

                let dy = springPos.y - targetOrigin.y
                let ty = (springVel.y + w * dy) * dt
                springPos.y = targetOrigin.y + (dy + ty) * e
                springVel.y = (springVel.y - w * ty) * e

                let dist = hypot(targetOrigin.x - springPos.x, targetOrigin.y - springPos.y)
                let speed = hypot(springVel.x, springVel.y)
                if dist < 0.2 && speed < 2.0 {
                    springPos = targetOrigin
                    springVel = .zero
                    onMove?(springPos)
                    if !isMouseDraggingCandidate && now >= highRateUntil {
                        link.isPaused = true
                        lastDisplayTickTime = 0
                    }
                } else {
                    onMove?(springPos)
                }
                return
            }
        }

        if !isMouseDraggingCandidate && !isUserDraggingSticker && now >= highRateUntil {
            link.isPaused = true
            lastDisplayTickTime = 0
        }
    }

    fileprivate func handleAXNotification(_ notif: String) {
        guard !detached else { return }
        switch notif {
        case kAXMovedNotification, kAXResizedNotification:
            syncVisibility()
            if lastVisibleState {
                syncWindowPosition()
            }
            boostRefreshRate(linger: 0.35)
        case kAXTitleChangedNotification:
            updateAnchorPageMatch()
            syncVisibility()
        case kAXWindowMiniaturizedNotification:
            isMiniaturized = true
            syncVisibility()
        case kAXWindowDeminiaturizedNotification:
            isMiniaturized = false
            syncVisibility()
        case kAXUIElementDestroyedNotification:
            onWindowDestroyed?()
        default:
            break
        }
    }

    private func subtreeContainsSnippet(_ root: AXUIElement, snippet: String) -> Bool {
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while !stack.isEmpty && visited < 24 {
            let (node, depth) = stack.removeLast()
            visited += 1
            if axCopyRole(node) == "AXSecureTextField" { continue }
            for attr in [kAXValueAttribute as String, kAXTitleAttribute as String, kAXDescriptionAttribute as String] {
                if let raw = axCopyString(node, attr) {
                    let norm = raw
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if norm.contains(snippet) { return true }
                }
            }
            if depth < 4 && visited < 24 {
                var kidsVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsVal) == .success,
                   let kids = kidsVal as? [AXUIElement] {
                    for kid in kids.prefix(16).reversed() {
                        stack.append((kid, depth + 1))
                    }
                }
            }
        }
        return false
    }

    private func currentClipAx(winAx: CGRect) -> CGRect {
        if let vp = viewportElement, let vpAx = axCopyFrame(vp), vpAx.width >= 60, vpAx.height >= 40 {
            let inter = winAx.intersection(vpAx)
            if !inter.isNull, inter.width >= 60, inter.height >= 40 {
                return inter
            }
        }
        return winAx
    }

    private func reacquireElementByFingerprint() -> AXUIElement? {
        guard !isOffAnchorPage, let fp = elementTextFingerprint, fp.count >= 4 else { return nil }
        let searchRoot = viewportElement ?? window
        var stack: [(AXUIElement, Int)] = [(searchRoot, 0)]
        var visited = 0
        let maxNodes = 650
        let maxDepth = 20
        var bestMatch: AXUIElement? = nil
        var bestArea = CGFloat.greatestFiniteMagnitude

        while !stack.isEmpty && visited < maxNodes {
            let (node, depth) = stack.removeLast()
            visited += 1
            let nodeRole = axCopyRole(node) ?? ""
            // Prune password fields and modal/overlay/search/navigation chrome completely
            if nodeRole == "AXSecureTextField" || nodeRole == "AXSheet" || nodeRole == "AXPopover"
                || nodeRole == "AXMenu" || nodeRole == "AXMenuBar" || nodeRole == "AXDialog" {
                continue
            }
            let nodeSub = axCopyString(node, kAXSubroleAttribute as String) ?? ""
            if nodeSub == "AXDialog" || nodeSub == "AXSystemDialog"
                || nodeSub == "AXLandmarkSearch" || nodeSub == "AXLandmarkNavigation" {
                continue
            }

            var matchedHere = false
            for attr in [kAXValueAttribute as String, kAXTitleAttribute as String, kAXDescriptionAttribute as String] {
                if let raw = axCopyString(node, attr) {
                    let norm = raw
                        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if norm.localizedCaseInsensitiveContains(fp) {
                        matchedHere = true
                        break
                    }
                }
            }
            if matchedHere {
                // Promote match to the expected semantic card container if we originally anchored to an AXDocumentArticle/AXRow/AXGroup
                var candidate: AXUIElement? = node
                if let expSub = elementSubrole, !expSub.isEmpty {
                    var cur: AXUIElement? = node
                    var foundCard: AXUIElement? = nil
                    for _ in 0..<5 {
                        guard let c = cur else { break }
                        let cs = axCopyString(c, kAXSubroleAttribute as String) ?? ""
                        if cs == expSub {
                            foundCard = c
                            break
                        }
                        if cs.hasPrefix("AXLandmark") || cs == "AXDialog" { break }
                        cur = axCopyParent(c)
                    }
                    candidate = foundCard ?? node
                } else if let expRole = elementRole, !expRole.isEmpty, nodeRole != expRole {
                    var cur: AXUIElement? = axCopyParent(node)
                    var foundRole: AXUIElement? = nil
                    for _ in 0..<3 {
                        guard let c = cur else { break }
                        let cr = axCopyRole(c) ?? ""
                        let cs = axCopyString(c, kAXSubroleAttribute as String) ?? ""
                        if cs.hasPrefix("AXLandmark") || cs == "AXDialog" { break }
                        if cr == expRole {
                            foundRole = c
                            break
                        }
                        cur = axCopyParent(c)
                    }
                    candidate = foundRole ?? node
                }

                if let cand = candidate, let r = axCopyFrame(cand), r.width >= 16, r.height >= 8 {
                    let secondaryOK = (elementSecondaryFingerprint == nil)
                        || subtreeContainsSnippet(cand, snippet: elementSecondaryFingerprint!)
                    if secondaryOK {
                        let area = r.width * r.height
                        if area < bestArea {
                            bestArea = area
                            bestMatch = cand
                        }
                    }
                }
            }

            if depth < maxDepth && visited < maxNodes {
                var kidsVal: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsVal) == .success,
                   let kids = kidsVal as? [AXUIElement] {
                    for kid in kids.prefix(24).reversed() {
                        stack.append((kid, depth + 1))
                    }
                }
            }
        }
        return bestMatch
    }

    @discardableResult
    private func pollElementPosition(currentWinAx: CGRect, isActivelyScrolling: Bool = false) -> Bool {
        guard !detached, !isUserDraggingSticker,
              hasActiveSubElement,
              let initSize = initialElementSize else { return false }
        guard CACurrentMediaTime() - lastWindowMoveTime >= 0.18 else { return false }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }

        updateAnchorPageMatch()
        if isOffAnchorPage {
            return false
        }

        let clipAx = currentClipAx(winAx: currentWinAx)

        // Deferred sub-element binding: wait until the user returns to the target tab/page, then lock onto the live AX node!
        if element == nil && isDeferredElementPending {
            let now = CACurrentMediaTime()
            if now - lastReacquireAttemptTime >= 0.35 {
                lastReacquireAttemptTime = now
                if let reacquired = reacquireElementByFingerprint(),
                   let rf = axCopyFrame(reacquired) {
                    self.element = reacquired
                    self.isDeferredElementPending = false
                    self.initialElementSize = rf.size
                    self.lastUnclippedElementHeight = rf.height
                    self.lastUnclippedElementTopLeftAx = rf.origin
                    if self.viewportElement == nil {
                        self.viewportElement = findViewportAncestor(of: reacquired, includeSelf: false)
                    }
                    let elRectAppKit = axRectToAppKit(rf)
                    let panelSz = hostPanel?.frame.size ?? CGSize(width: 390, height: 340)
                    let rawPt: CGPoint = (rf.width <= 460)
                        ? CGPoint(x: elRectAppKit.maxX + 14, y: elRectAppKit.minY - panelSz.height - 8)
                        : CGPoint(x: min(elRectAppKit.maxX - panelSz.width, elRectAppKit.minX + 320), y: elRectAppKit.minY - panelSz.height - 8)
                    let clamped = clampOriginFn(rawPt)
                    let elTopLeftAppKit = CGPoint(x: rf.minX, y: primaryScreenHeight() - rf.minY)
                    self.elementRelOffsetFromTopLeft = CGPoint(
                        x: clamped.x - elTopLeftAppKit.x,
                        y: clamped.y - elTopLeftAppKit.y
                    )
                    let winAppKit = axRectToAppKit(currentWinAx)
                    self.relOffsetFromWindowTopLeft = CGPoint(
                        x: clamped.x - winAppKit.minX,
                        y: clamped.y - winAppKit.maxY
                    )
                    setTargetOrigin(clamped, teleport: true)
                    isElementScrolledOut = false
                    syncVisibility()
                    return true
                }
            }
            if !isElementScrolledOut {
                isElementScrolledOut = true
                syncVisibility()
            }
            return false
        }

        guard let elOffset = elementRelOffsetFromTopLeft else { return false }
        var rawFrame: CGRect? = element.flatMap { axCopyElementRawFrame($0) }

        if rawFrame == nil {
            // AX handle became invalid (tab switch, React re-render, or virtualized list scroll).
            // Keep sticker hidden while missing and periodically re-acquire by text fingerprint!
            if !isElementScrolledOut {
                isElementScrolledOut = true
                syncVisibility()
            }
            let now = CACurrentMediaTime()
            if now - lastReacquireAttemptTime >= 0.45 {
                lastReacquireAttemptTime = now
                if let reacquired = reacquireElementByFingerprint(),
                   let rf = axCopyElementRawFrame(reacquired) {
                    self.element = reacquired
                    rawFrame = rf
                }
            }
            if rawFrame == nil {
                return false
            }
        }

        let elAx = rawFrame!
        let vis = elAx.intersection(clipAx)
        let minH = min(10.0, max(3.0, initSize.height * 0.12))
        let minW = min(10.0, max(3.0, initSize.width * 0.15))
        let scrolledOut = elAx.width < minW || elAx.height < minH || vis.isNull || vis.height < minH || vis.width < minW

        if scrolledOut {
            if !isElementScrolledOut {
                isElementScrolledOut = true
                syncVisibility()
            }
            return false
        }

        // Element is visible in viewport: compute true unclipped top-left first so re-entry teleports accurately.
        if elAx.minY > clipAx.minY + 3.0 && elAx.maxY < clipAx.maxY - 3.0 {
            lastUnclippedElementHeight = elAx.height
        }
        // Compensate for Chromium/Electron top-edge clipping where minY clamps at clipAx.minY while height shrinks
        let trueTopY: CGFloat = (elAx.minY <= clipAx.minY + 2.5 && elAx.height < lastUnclippedElementHeight - 1.5)
            ? (elAx.maxY - lastUnclippedElementHeight)
            : elAx.minY
        let topLeftAx = CGPoint(x: elAx.minX, y: trueTopY)
        lastUnclippedElementTopLeftAx = topLeftAx

        let elTopLeftAppKit = CGPoint(x: topLeftAx.x, y: primaryScreenHeight() - topLeftAx.y)
        let candidate = CGPoint(x: elTopLeftAppKit.x + elOffset.x, y: elTopLeftAppKit.y + elOffset.y)
        let winAppKit = axRectToAppKit(currentWinAx)
        let newRelTopLeft = CGPoint(
            x: candidate.x - winAppKit.minX,
            y: candidate.y - winAppKit.maxY
        )

        if isElementScrolledOut {
            // Just scrolled back into view: snap offset & spring to candidate BEFORE fading in!
            relOffsetFromWindowTopLeft = newRelTopLeft
            setTargetOrigin(candidate, teleport: true)
            isElementScrolledOut = false
            syncVisibility()
            return true
        }

        guard hypot(
            newRelTopLeft.x - relOffsetFromWindowTopLeft.x,
            newRelTopLeft.y - relOffsetFromWindowTopLeft.y
        ) >= 0.5 else {
            return false
        }
        relOffsetFromWindowTopLeft = newRelTopLeft
        setTargetOrigin(candidate)
        return true
    }
}

// MARK: - Claude SDK Streaming Runner

final class ClaudeStickerRunner {
    private var currentProcess: Process?
    private let queue = DispatchQueue(label: "com.agysense.sticker.claude")

    static func resolveClaudePath() -> String {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return "/usr/bin/env"
    }

    static func loadStickerSkillPrompt() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates: [String] = [
            home + "/.claude/skills/agy-sticker/SKILL.md",
            home + "/.agents/skills/agy-sticker/SKILL.md",
        ]
        if let exeURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let relSkill = exeURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("skills/agy-sticker/SKILL.md").path
            candidates.append(relSkill)
        }

        for path in candidates {
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("---") {
                let afterOpen = body.dropFirst(3)
                if let closeRange = afterOpen.range(of: "\n---") {
                    body = String(afterOpen[closeRange.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if !body.isEmpty { return body }
        }
        return nil
    }

    static func stickerWorkspaceURL() -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgySense/stickers/workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url
        }
        return FileManager.default.temporaryDirectory
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self, let p = self.currentProcess else { return }
            self.currentProcess = nil
            if p.isRunning {
                p.interrupt() // SIGINT so Claude Code flushes session JSONL cleanly
                self.queue.asyncAfter(deadline: .now() + 0.25) {
                    if p.isRunning { p.terminate() }
                }
            }
        }
    }

    func run(
        prompt: String,
        sessionId: String?,
        model: String,
        onSessionId: @escaping (String) -> Void,
        onTextDelta: @escaping (String) -> Void,
        onToolStatus: @escaping (String?) -> Void,
        onComplete: @escaping (String?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            if let p = self.currentProcess, p.isRunning {
                p.interrupt()
                self.queue.asyncAfter(deadline: .now() + 0.2) {
                    if p.isRunning { p.terminate() }
                }
            }

            let claudePath = Self.resolveClaudePath()
            let proc = Process()
            var args: [String] = []
            if claudePath == "/usr/bin/env" {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                args.append("claude")
            } else {
                proc.executableURL = URL(fileURLWithPath: claudePath)
            }

            let disallowedProtectedPaths = [
                "Bash(find:*)",
                "Read(~/Library/Mobile Documents/**)",
                "Grep(~/Library/Mobile Documents/**)",
                "Glob(~/Library/Mobile Documents/**)",
                "Read(/Users/*/Library/Mobile Documents/**)",
                "Grep(/Users/*/Library/Mobile Documents/**)",
                "Glob(/Users/*/Library/Mobile Documents/**)",
                "Read(~/Documents/**)",
                "Grep(~/Documents/**)",
                "Glob(~/Documents/**)",
                "Read(~/Downloads/**)",
                "Grep(~/Downloads/**)",
                "Glob(~/Downloads/**)",
                "Read(~/Pictures/**)",
                "Read(~/Movies/**)",
                "Read(~/Music/**)",
            ].joined(separator: ",")

            args += [
                "-p", prompt,
                "--output-format", "stream-json",
                "--verbose",
                "--include-partial-messages",
                "--model", model,
                "--permission-mode", "auto",
                "--permission-prompts", "none",
                "--disallowedTools", disallowedProtectedPaths,
            ]
            if let sid = sessionId, !sid.isEmpty {
                args += ["--resume", sid]
            } else if let skillPrompt = Self.loadStickerSkillPrompt() {
                args += ["--append-system-prompt", skillPrompt]
            }

            proc.arguments = args
            proc.currentDirectoryURL = Self.stickerWorkspaceURL()

            // Ensure PATH includes ~/.local/bin and /opt/homebrew/bin so CLI tools (claude, rg, etc.) are found
            var env = ProcessInfo.processInfo.environment
            let homeBin = FileManager.default.homeDirectoryForCurrentUser.path + "/.local/bin"
            let existingPath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = "\(homeBin):/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
            // Avoid nested Claude Code session guard if launched from inside Claude
            env.removeValue(forKey: "CLAUDECODE")
            proc.environment = env

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            self.currentProcess = proc

            var lineBuffer = Data()
            let stderrLock = NSLock()
            var stderrBuffer = Data()
            var receivedAnyDelta = false
            var finalError: String? = nil

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                stderrLock.lock()
                if stderrBuffer.count < 16_384 {
                    stderrBuffer.append(chunk.prefix(16_384 - stderrBuffer.count))
                }
                stderrLock.unlock()
            }

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { return }
                lineBuffer.append(chunk)
                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer.subdata(in: 0..<nl)
                    lineBuffer.removeSubrange(0...nl)
                    guard !lineData.isEmpty,
                          let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                        continue
                    }
                    let type = obj["type"] as? String ?? ""
                    if let sid = obj["session_id"] as? String, !sid.isEmpty {
                        DispatchQueue.main.async { onSessionId(sid) }
                    }
                    if type == "stream_event", let ev = obj["event"] as? [String: Any] {
                        let evType = ev["type"] as? String ?? ""
                        if evType == "content_block_delta",
                           let delta = ev["delta"] as? [String: Any],
                           let dType = delta["type"] as? String,
                           dType == "text_delta",
                           let text = delta["text"] as? String {
                            receivedAnyDelta = true
                            DispatchQueue.main.async {
                                onToolStatus(nil)
                                onTextDelta(text)
                            }
                        } else if evType == "content_block_start",
                                  let block = ev["content_block"] as? [String: Any],
                                  let bType = block["type"] as? String,
                                  bType == "tool_use",
                                  let name = block["name"] as? String {
                            DispatchQueue.main.async {
                                onToolStatus("Using \(name)…")
                            }
                        }
                    } else if type == "result" {
                        if let isErr = obj["is_error"] as? Bool, isErr {
                            finalError = (obj["result"] as? String) ?? "Claude returned an error."
                        } else if !receivedAnyDelta, let resText = obj["result"] as? String, !resText.isEmpty {
                            DispatchQueue.main.async { onTextDelta(resText) }
                        }
                    }
                }
            }

            proc.terminationHandler = { [weak self] p in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                stderrLock.lock()
                let errData = stderrBuffer
                stderrLock.unlock()
                let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationStatus != 0 && finalError == nil && !receivedAnyDelta {
                    finalError = (errStr?.isEmpty == false) ? errStr : "claude exited with status \(p.terminationStatus)"
                }
                self?.queue.async {
                    if self?.currentProcess === p { self?.currentProcess = nil }
                }
                DispatchQueue.main.async {
                    onToolStatus(nil)
                    onComplete(finalError)
                }
            }

            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async {
                    onComplete("Failed to launch claude: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - Sticker ViewModel

final class StickerViewModel: ObservableObject {
    let id: String
    @Published var title: String
    @Published var appBadge: String?
    @Published var isAnchored: Bool
    @Published var isPinned: Bool = false
    @Published var messages: [StickerMessage] = []
    @Published var inputText: String = ""
    @Published var isStreaming: Bool = false
    @Published var sessionId: String? = nil

    let model: String
    private var anchorContext: String?
    private var pendingReanchorContext: String?
    private let runner = ClaudeStickerRunner()
    private var activeRunGen: Int = 0
    var onPinChanged: ((Bool) -> Void)?
    var onPinDragPreview: ((CGPoint) -> Void)?
    var onPinDropRebind: ((CGPoint) -> Void)?
    var onPinDragEnded: (() -> Void)?
    var onStreamingChanged: ((Bool) -> Void)?
    var onRequestClose: (() -> Void)?

    init(id: String, title: String, appBadge: String?, isAnchored: Bool, model: String, anchorContext: String?) {
        self.id = id
        self.title = title
        self.appBadge = appBadge
        self.isAnchored = isAnchored
        self.model = model
        self.anchorContext = anchorContext
    }

    func applyReanchor(appBadge: String, newContext: String) {
        self.isPinned = false
        self.isAnchored = true
        self.appBadge = appBadge
        self.anchorContext = newContext
        if sessionId != nil {
            self.pendingReanchorContext = newContext
        }
        let note = "📎 _Re-anchored to **\(appBadge)** — next message will include its context._"
        if let lastIdx = messages.indices.last,
           messages[lastIdx].role == .assistant,
           messages[lastIdx].text.hasPrefix("📎 _Re-anchored to ") {
            messages[lastIdx].text = note
        } else {
            messages.append(StickerMessage(role: .assistant, text: note))
        }
    }

    func stopStreaming(appendMarker: Bool = true) {
        guard isStreaming else { return }
        activeRunGen += 1
        runner.cancel()
        isStreaming = false
        onStreamingChanged?(false)
        if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
            messages[lastIdx].statusText = nil
            if appendMarker {
                if messages[lastIdx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    messages[lastIdx].text = "⏹ _(Stopped)_"
                } else {
                    messages[lastIdx].text += "\n\n⏹ _(Stopped)_"
                }
            }
        }
    }

    func sendUserMessage(_ text: String, context: String? = nil, imagePath: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isStreaming {
            stopStreaming(appendMarker: true)
        }

        let validImagePath: String? = {
            guard let img = imagePath, !img.isEmpty, FileManager.default.fileExists(atPath: img) else { return nil }
            return img
        }()

        messages.append(StickerMessage(role: .user, text: trimmed, statusText: nil, imagePath: validImagePath))
        let assistantIdx = messages.count
        messages.append(StickerMessage(role: .assistant, text: "", statusText: "Thinking…"))
        isStreaming = true
        onStreamingChanged?(true)
        activeRunGen += 1
        let gen = activeRunGen

        var fullPrompt = trimmed
        if sessionId == nil {
            var ctxParts: [String] = []
            if let autoCtx = anchorContext, !autoCtx.isEmpty {
                ctxParts.append(autoCtx)
            }
            if let ctx = context, !ctx.isEmpty {
                ctxParts.append("caller_context: \(ctx)")
            }
            if let img = validImagePath {
                ctxParts.append("screenshot_path: \(img)")
            }
            if !ctxParts.isEmpty {
                fullPrompt = "<sticker_context>\n" + ctxParts.joined(separator: "\n") + "\n</sticker_context>\n\nUser message:\n" + trimmed
            }
        } else {
            var extra: [String] = []
            if let reCtx = pendingReanchorContext, !reCtx.isEmpty {
                extra.append(reCtx)
                pendingReanchorContext = nil
            }
            if let ctx = context, !ctx.isEmpty { extra.append("caller_context: \(ctx)") }
            if let img = validImagePath {
                extra.append("screenshot_path: \(img)")
            }
            if !extra.isEmpty {
                fullPrompt = "<updated_sticker_context>\n" + extra.joined(separator: "\n") + "\n</updated_sticker_context>\n\nUser message:\n" + trimmed
            }
        }

        runner.run(
            prompt: fullPrompt,
            sessionId: sessionId,
            model: model,
            onSessionId: { [weak self] sid in
                if !sid.isEmpty {
                    self?.sessionId = sid
                }
            },
            onTextDelta: { [weak self] delta in
                guard let self, self.activeRunGen == gen, assistantIdx < self.messages.count else { return }
                self.messages[assistantIdx].text += delta
            },
            onToolStatus: { [weak self] status in
                guard let self, self.activeRunGen == gen, assistantIdx < self.messages.count else { return }
                self.messages[assistantIdx].statusText = status
            },
            onComplete: { [weak self] err in
                guard let self, self.activeRunGen == gen, assistantIdx < self.messages.count else { return }
                self.isStreaming = false
                self.onStreamingChanged?(false)
                self.messages[assistantIdx].statusText = nil
                if let err, self.messages[assistantIdx].text.isEmpty {
                    self.messages[assistantIdx].text = "⚠️ \(err)"
                }
            }
        )
    }

    func submitInput() {
        let text = inputText
        inputText = ""
        sendUserMessage(text)
    }

    func togglePin() {
        isPinned.toggle()
        if isPinned { isAnchored = false }
        onPinChanged?(isPinned)
    }

    func cancel() {
        runner.cancel()
    }
}

// MARK: - SwiftUI Sticker View

private final class AnchorHighlightOverlay {
    private var panel: NSPanel?

    func show(rectAppKit: CGRect) {
        if panel == nil {
            let p = NSPanel(
                contentRect: rectAppKit,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .screenSaver
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let box = NSView(frame: CGRect(origin: .zero, size: rectAppKit.size))
            box.wantsLayer = true
            box.layer?.cornerRadius = 8
            box.layer?.borderWidth = 2.0
            box.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
            box.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
            p.contentView = box
            self.panel = p
        }
        guard let p = panel else { return }
        p.setFrame(rectAppKit, display: true)
        p.contentView?.frame = CGRect(origin: .zero, size: rectAppKit.size)
        if !p.isVisible {
            p.orderFront(nil)
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private final class PinDragNSView: NSView {
    var isPinned: Bool = false { didSet { updateIcon() } }
    var onClick: (() -> Void)?
    var onDragPreview: ((CGPoint) -> Void)?
    var onDropRebind: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?

    private let imageView = NSImageView()
    private var downScreenPt: CGPoint = .zero
    private var isDraggingPin = false
    private var lastPreviewTime: CFTimeInterval = 0

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageAlignment = .alignCenter
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateIcon()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateIcon() {
        let name = (isPinned || isDraggingPin) ? "pin.fill" : "pin"
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        imageView.image = NSImage(systemSymbolName: name, accessibilityDescription: "Pin")?.withSymbolConfiguration(cfg)
        imageView.contentTintColor = (isPinned || isDraggingPin) ? .controlAccentColor : .secondaryLabelColor
    }

    override func mouseDown(with event: NSEvent) {
        downScreenPt = NSEvent.mouseLocation
        isDraggingPin = false
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        if !isDraggingPin && hypot(cur.x - downScreenPt.x, cur.y - downScreenPt.y) >= 5.0 {
            isDraggingPin = true
            updateIcon()
            NSCursor.crosshair.push()
        }
        if isDraggingPin {
            let now = CACurrentMediaTime()
            if now - lastPreviewTime >= 0.04 {
                lastPreviewTime = now
                onDragPreview?(cur)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingPin {
            isDraggingPin = false
            updateIcon()
            NSCursor.pop()
            onDragEnd?()
            onDropRebind?(NSEvent.mouseLocation)
        } else {
            onClick?()
        }
    }
}

private struct PinDragButton: NSViewRepresentable {
    let isPinned: Bool
    let onClick: () -> Void
    let onDragPreview: (CGPoint) -> Void
    let onDropRebind: (CGPoint) -> Void
    let onDragEnd: () -> Void

    func makeNSView(context: Context) -> PinDragNSView {
        let v = PinDragNSView(frame: CGRect(x: 0, y: 0, width: 22, height: 22))
        v.isPinned = isPinned
        v.onClick = onClick
        v.onDragPreview = onDragPreview
        v.onDropRebind = onDropRebind
        v.onDragEnd = onDragEnd
        return v
    }

    func updateNSView(_ nsView: PinDragNSView, context: Context) {
        nsView.isPinned = isPinned
        nsView.onClick = onClick
        nsView.onDragPreview = onDragPreview
        nsView.onDropRebind = onDropRebind
        nsView.onDragEnd = onDragEnd
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

// MARK: - Rich Markdown Renderer & Native Selectable NSTextView (Zero SwiftUI SelectionOverlay)

private final class MarkdownTextView: NSTextView {
    var lastRenderedKey: String = ""
    var lastContainerWidth: CGFloat = 0

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let w = max(40, newSize.width)
        if abs(w - lastContainerWidth) > 0.5 {
            lastContainerWidth = w
            textContainer?.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
        }
    }
}

private func applyBareURLDetection(to attr: NSMutableAttributedString) {
    guard attr.length > 0,
          let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
        return
    }
    let full = NSRange(location: 0, length: attr.length)
    for match in detector.matches(in: attr.string, options: [], range: full) {
        guard let url = match.url else { continue }
        if attr.attribute(.link, at: match.range.location, effectiveRange: nil) == nil {
            attr.addAttributes([
                .link: url,
                .foregroundColor: NSColor.linkColor,
            ], range: match.range)
        }
    }
}

private func renderInlineMarkdown(
    _ text: String,
    baseFont: NSFont,
    textColor: NSColor,
    paragraph: NSParagraphStyle
) -> NSAttributedString {
    let inlineCodeFont = NSFont.monospacedSystemFont(ofSize: max(10.5, baseFont.pointSize - 1.0), weight: .medium)
    if let md = try? AttributedString(
        markdown: text,
        options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) {
        let res = NSMutableAttributedString()
        for run in md.runs {
            let s = String(md[run.range].characters)
            var font = baseFont
            var attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = inlineCodeFont
                    attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.09)
                } else {
                    if intent.contains(.stronglyEmphasized) {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    }
                    if intent.contains(.emphasized) {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    }
                }
                if intent.contains(.strikethrough) {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor.linkColor
            }
            attrs[.font] = font
            res.append(NSAttributedString(string: s, attributes: attrs))
        }
        applyBareURLDetection(to: res)
        return res
    }
    let fallback = NSMutableAttributedString(string: text, attributes: [
        .font: baseFont,
        .foregroundColor: textColor,
        .paragraphStyle: paragraph,
    ])
    applyBareURLDetection(to: fallback)
    return fallback
}

private func renderStickerMarkdown(_ raw: String, isPlainUserText: Bool) -> NSAttributedString {
    let baseFont = NSFont.systemFont(ofSize: 12.5)
    let textColor = NSColor.labelColor
    if isPlainUserText {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 2.0
        let attr = NSMutableAttributedString(string: raw, attributes: [
            .font: baseFont,
            .foregroundColor: textColor,
            .paragraphStyle: p,
        ])
        applyBareURLDetection(to: attr)
        return attr
    }

    let out = NSMutableAttributedString()
    let codeFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.components(separatedBy: "\n")

    var inCodeBlock = false
    var codeLines: [String] = []

    func appendNewlineIfNeeded() {
        if out.length > 0 {
            out.append(NSAttributedString(string: "\n"))
        }
    }

    func flushCodeBlock() {
        guard !codeLines.isEmpty else { return }
        appendNewlineIfNeeded()
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 2.0
        p.firstLineHeadIndent = 8
        p.headIndent = 8
        p.paragraphSpacingBefore = 3
        p.paragraphSpacing = 5
        let body = codeLines.joined(separator: "\n")
        out.append(NSAttributedString(string: body, attributes: [
            .font: codeFont,
            .foregroundColor: textColor.withAlphaComponent(0.92),
            .backgroundColor: NSColor.labelColor.withAlphaComponent(0.075),
            .paragraphStyle: p,
        ]))
        codeLines.removeAll()
    }

    let orderedRegex = try? NSRegularExpression(pattern: "^([0-9]+[.)])\\s+(.*)$")

    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if inCodeBlock {
                flushCodeBlock()
                inCodeBlock = false
            } else {
                inCodeBlock = true
            }
            continue
        }
        if inCodeBlock {
            codeLines.append(line)
            continue
        }
        if trimmed.isEmpty {
            continue
        }

        appendNewlineIfNeeded()

        // Horizontal rule
        if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = 3
            p.paragraphSpacing = 5
            out.append(NSAttributedString(string: "────────────────────────", attributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: NSColor.separatorColor,
                .paragraphStyle: p,
            ]))
            continue
        }

        // Headings
        if trimmed.hasPrefix("#### ") {
            let p = NSMutableParagraphStyle(); p.paragraphSpacingBefore = 5; p.paragraphSpacing = 2
            out.append(renderInlineMarkdown(String(trimmed.dropFirst(5)), baseFont: .systemFont(ofSize: 12.5, weight: .semibold), textColor: textColor, paragraph: p))
            continue
        }
        if trimmed.hasPrefix("### ") {
            let p = NSMutableParagraphStyle(); p.paragraphSpacingBefore = 6; p.paragraphSpacing = 2.5
            out.append(renderInlineMarkdown(String(trimmed.dropFirst(4)), baseFont: .systemFont(ofSize: 13.0, weight: .semibold), textColor: textColor, paragraph: p))
            continue
        }
        if trimmed.hasPrefix("## ") {
            let p = NSMutableParagraphStyle(); p.paragraphSpacingBefore = 7; p.paragraphSpacing = 3
            out.append(renderInlineMarkdown(String(trimmed.dropFirst(3)), baseFont: .systemFont(ofSize: 13.5, weight: .bold), textColor: textColor, paragraph: p))
            continue
        }
        if trimmed.hasPrefix("# ") {
            let p = NSMutableParagraphStyle(); p.paragraphSpacingBefore = 7; p.paragraphSpacing = 3
            out.append(renderInlineMarkdown(String(trimmed.dropFirst(2)), baseFont: .systemFont(ofSize: 14.5, weight: .bold), textColor: textColor, paragraph: p))
            continue
        }

        // Blockquote
        if trimmed.hasPrefix("> ") || trimmed == ">" {
            let body = trimmed.hasPrefix("> ") ? String(trimmed.dropFirst(2)) : ""
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2.2
            p.firstLineHeadIndent = 6
            p.headIndent = 16
            p.paragraphSpacing = 4
            out.append(NSAttributedString(string: "┃ ", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .bold),
                .foregroundColor: NSColor.controlAccentColor.withAlphaComponent(0.7),
                .paragraphStyle: p,
            ]))
            out.append(renderInlineMarkdown(body, baseFont: baseFont, textColor: NSColor.secondaryLabelColor, paragraph: p))
            continue
        }

        // Unordered list (supports leading indent)
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
        let nestLevel = min(3, leadingSpaces / 2)
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
            let content = String(trimmed.dropFirst(2))
            let indent = CGFloat(nestLevel) * 12.0
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2.2
            p.firstLineHeadIndent = 2 + indent
            p.headIndent = 14 + indent
            p.paragraphSpacing = 3
            out.append(NSAttributedString(string: "• ", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: p,
            ]))
            out.append(renderInlineMarkdown(content, baseFont: baseFont, textColor: textColor, paragraph: p))
            continue
        }

        // Ordered list (e.g. "1. item" or "2) item")
        if let regex = orderedRegex {
            let ns = trimmed as NSString
            if let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges >= 3 {
                let marker = ns.substring(with: m.range(at: 1))
                let content = ns.substring(with: m.range(at: 2))
                let indent = CGFloat(nestLevel) * 12.0
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 2.2
                p.firstLineHeadIndent = 2 + indent
                p.headIndent = 20 + indent
                p.paragraphSpacing = 3
                out.append(NSAttributedString(string: "\(marker) ", attributes: [
                    .font: NSFont.systemFont(ofSize: 12.0, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: p,
                ]))
                out.append(renderInlineMarkdown(content, baseFont: baseFont, textColor: textColor, paragraph: p))
                continue
            }
        }

        // Regular paragraph line
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 2.5
        p.paragraphSpacing = 4.5
        out.append(renderInlineMarkdown(line, baseFont: baseFont, textColor: textColor, paragraph: p))
    }

    if inCodeBlock {
        flushCodeBlock()
    }
    return out
}

private struct SelectableMarkdownView: NSViewRepresentable {
    let markdown: String
    let isPlainUserText: Bool
    let fitToContentWidth: Bool

    func makeNSView(context: Context) -> MarkdownTextView {
        let tv = MarkdownTextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.allowsUndo = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = false
        tv.linkTextAttributes = [
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        return tv
    }

    func updateNSView(_ tv: MarkdownTextView, context: Context) {
        let key = (isPlainUserText ? "u:" : "m:") + markdown
        if tv.lastRenderedKey != key {
            tv.lastRenderedKey = key
            tv.textStorage?.setAttributedString(renderStickerMarkdown(markdown, isPlainUserText: isPlainUserText))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView tv: MarkdownTextView, context: Context) -> CGSize? {
        let maxW = max(60, proposal.width ?? 320)
        let key = (isPlainUserText ? "u:" : "m:") + markdown
        if tv.lastRenderedKey != key {
            tv.lastRenderedKey = key
            tv.textStorage?.setAttributedString(renderStickerMarkdown(markdown, isPlainUserText: isPlainUserText))
        }
        guard let tc = tv.textContainer, let lm = tv.layoutManager else {
            return CGSize(width: maxW, height: 18)
        }
        tc.containerSize = NSSize(width: maxW, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let h = ceil(max(16, used.height + 2))
        let w = fitToContentWidth ? min(maxW, ceil(max(24, used.width + 2))) : maxW
        return CGSize(width: w, height: h)
    }
}

private struct StickerView: View {
    @ObservedObject var vm: StickerViewModel
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 6) {
                if vm.isAnchored {
                    Image(systemName: "paperclip")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .help("Anchored to \(vm.appBadge ?? "window") (drag to reposition, click Pin to detach)")
                }
                Text(vm.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let badge = vm.appBadge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                PinDragButton(
                    isPinned: vm.isPinned,
                    onClick: { vm.togglePin() },
                    onDragPreview: { pt in vm.onPinDragPreview?(pt) },
                    onDropRebind: { pt in vm.onPinDropRebind?(pt) },
                    onDragEnd: { vm.onPinDragEnded?() }
                )
                .frame(width: 22, height: 22)
                .help(vm.isPinned ? "Click to unpin · Drag onto any UI element to re-anchor" : "Click to Pin on top · Drag onto any UI element to re-anchor")

                Button(action: { vm.onRequestClose?() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.04))

            Divider().opacity(0.4)

            // Messages
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(vm.messages) { msg in
                            messageRow(msg)
                                .id(msg.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: vm.messages.last?.text) { _, _ in
                    if let lastId = vm.messages.last?.id {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }

            Divider().opacity(0.4)

            // Input bar
            HStack(spacing: 8) {
                TextField("Ask a follow-up…", text: $vm.inputText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onSubmit {
                        vm.submitInput()
                    }
                    .onKeyPress(.escape) {
                        if vm.isStreaming {
                            vm.stopStreaming()
                            return .handled
                        }
                        if vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            vm.onRequestClose?()
                            return .handled
                        }
                        return .ignored
                    }

                if vm.isStreaming {
                    Button(action: { vm.stopStreaming() }) {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.red.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                    .help("Stop (Esc)")

                    if !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: { vm.submitInput() }) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 17))
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Stop & send correction")
                    }
                } else {
                    Button(action: { vm.submitInput() }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 17))
                            .foregroundColor(
                                vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? .secondary.opacity(0.5)
                                    : .accentColor
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.03))
        }
        .background(VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .frame(minWidth: 320, minHeight: 220)
    }

    @ViewBuilder
    private func messageRow(_ msg: StickerMessage) -> some View {
        if msg.role == .user {
            HStack {
                Spacer(minLength: 36)
                VStack(alignment: .trailing, spacing: 5) {
                    if let imgPath = msg.imagePath, let nsImg = loadCachedStickerThumbnail(imgPath) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 220, maxHeight: 128)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                            )
                            .onTapGesture {
                                NSWorkspace.shared.open(URL(fileURLWithPath: imgPath))
                            }
                            .help("Attached image: \((imgPath as NSString).lastPathComponent) — Click to open")
                    }
                    SelectableMarkdownView(markdown: msg.text, isPlainUserText: true, fitToContentWidth: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if !msg.text.isEmpty {
                    SelectableMarkdownView(markdown: msg.text, isPlainUserText: false, fitToContentWidth: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let status = msg.statusText {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }
}

// MARK: - Recent AX Anchor Recorder & Smart Target Resolution

private struct HistoricalAXAnchorRecord {
    var firstSeenTs: Double
    var lastSeenTs: Double
    var snapshot: AXAnchorSnapshot
}

private func findElementBySnippetInWindow(_ winEl: AXUIElement, snippet: String) -> AXUIElement? {
    guard snippet.count >= 4 else { return nil }
    let root = findWebAreaInWindow(winEl).element ?? winEl
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    var bestEl: AXUIElement? = nil
    var bestArea = CGFloat.greatestFiniteMagnitude

    while !stack.isEmpty && visited < 650 {
        let (node, depth) = stack.removeLast()
        visited += 1
        let role = axCopyRole(node) ?? ""
        if role == "AXSecureTextField" || role == "AXSheet" || role == "AXPopover"
            || role == "AXMenu" || role == "AXMenuBar" || role == "AXDialog" {
            continue
        }
        let sub = axCopyString(node, kAXSubroleAttribute as String) ?? ""
        if sub == "AXDialog" || sub == "AXSystemDialog"
            || sub == "AXLandmarkSearch" || sub == "AXLandmarkNavigation" {
            continue
        }
        var matched = false
        for attr in [kAXValueAttribute as String, kAXTitleAttribute as String, kAXDescriptionAttribute as String] {
            if let raw = axCopyString(node, attr) {
                let norm = raw
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if norm.localizedCaseInsensitiveContains(snippet) {
                    matched = true
                    break
                }
            }
        }
        if matched, let r = axCopyFrame(node), r.width >= 16, r.height >= 8 {
            let area = r.width * r.height
            if area < bestArea {
                bestArea = area
                bestEl = node
            }
        }
        if depth < 20 && visited < 650 {
            var kidsVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsVal) == .success,
               let kids = kidsVal as? [AXUIElement] {
                for kid in kids.prefix(24).reversed() {
                    stack.append((kid, depth + 1))
                }
            }
        }
    }
    return bestEl
}

private final class RecentAXAnchorRecorder {
    private var records: [HistoricalAXAnchorRecord] = []
    private var eventMonitor: Any?
    private var pollTimer: Timer?
    private var workspaceToken: NSObjectProtocol?
    private var pendingMouseWork: DispatchWorkItem?
    private var lastKeySampleTime: CFTimeInterval = 0

    func start() {
        stop()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .keyUp]) { [weak self] event in
            guard let self else { return }
            switch event.type {
            case .leftMouseUp:
                self.pendingMouseWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.sampleFrontmost()
                }
                self.pendingMouseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.07, execute: work)
            case .keyUp:
                let mods = event.modifierFlags.intersection([.shift, .command])
                let now = CACurrentMediaTime()
                if !mods.isEmpty && now - self.lastKeySampleTime >= 0.45 {
                    self.lastKeySampleTime = now
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.sampleFrontmost()
                    }
                }
            default:
                break
            }
        }
        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.sampleFrontmost()
        }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sampleFrontmost()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.pollTimer = timer
        sampleFrontmost()
    }

    func stop() {
        pendingMouseWork?.cancel()
        pendingMouseWork = nil
        pollTimer?.invalidate()
        pollTimer = nil
        if let mon = eventMonitor {
            NSEvent.removeMonitor(mon)
            eventMonitor = nil
        }
        if let tok = workspaceToken {
            NSWorkspace.shared.notificationCenter.removeObserver(tok)
            workspaceToken = nil
        }
    }

    func sampleFrontmost() {
        guard AXIsProcessTrusted() else { return }
        guard let snap = captureFrontmostAXAnchor(reqX: nil, reqY: nil, wakeElectron: false),
              !snap.isSensitive else { return }
        let now = Date().timeIntervalSince1970
        if let last = records.last,
           last.snapshot.pid == snap.pid,
           last.snapshot.windowID == snap.windowID,
           (last.snapshot.anchorDocURL ?? "") == (snap.anchorDocURL ?? ""),
           last.snapshot.windowTitle == snap.windowTitle,
           (last.snapshot.selectedText ?? "") == (snap.selectedText ?? ""),
           (last.snapshot.elementTextFingerprint ?? "") == (snap.elementTextFingerprint ?? "") {
            records[records.count - 1].lastSeenTs = now
            if (last.snapshot.selectedText ?? "").isEmpty && !(snap.selectedText ?? "").isEmpty {
                records[records.count - 1].snapshot = snap
            }
        } else {
            records.append(HistoricalAXAnchorRecord(firstSeenTs: now, lastSeenTs: now, snapshot: snap))
        }
        let cutoff = now - 300.0
        if records.count > 140 || (records.first?.lastSeenTs ?? now) < cutoff {
            records.removeAll { $0.lastSeenTs < cutoff }
            if records.count > 140 {
                records.removeFirst(records.count - 140)
            }
        }
    }

    func historyJSON(lastSeconds: Double) -> [[String: Any]] {
        sampleFrontmost()
        let cutoff = Date().timeIntervalSince1970 - max(5.0, lastSeconds)
        return records
            .filter { $0.lastSeenTs >= cutoff }
            .reversed()
            .prefix(40)
            .map { rec in
                [
                    "ts_start": round(rec.firstSeenTs * 100.0) / 100.0,
                    "ts_end": round(rec.lastSeenTs * 100.0) / 100.0,
                    "app": rec.snapshot.appName,
                    "bundle_id": rec.snapshot.bundleId,
                    "window": rec.snapshot.windowTitle,
                    "url": rec.snapshot.anchorDocURL ?? "",
                    "selected_text": rec.snapshot.selectedText ?? "",
                    "element_fingerprint": rec.snapshot.elementTextFingerprint ?? "",
                ]
            }
    }

    private func cleanOpt(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    func resolveSmartAnchor(req: StickerOpenRequest) -> AXAnchorSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let tApp = cleanOpt(req.targetApp)
        let tURL = cleanOpt(req.targetURL)
        let tWin = cleanOpt(req.targetWindow)
        let tText = cleanOpt(req.targetText)

        if req.targetTimestamp == nil && tApp == nil && tURL == nil && tWin == nil && tText == nil {
            return captureFrontmostAXAnchor(reqX: req.x, reqY: req.y)
        }

        sampleFrontmost()
        let now = Date().timeIntervalSince1970

        // 1. Match against recent historical AX snapshots (handles Tab A -> switch to Tab B before open runs!)
        var bestRec: HistoricalAXAnchorRecord? = nil
        var bestScore = -Double.greatestFiniteMagnitude

        for rec in records {
            let snap = rec.snapshot
            guard NSRunningApplication(processIdentifier: snap.pid) != nil else { continue }
            if let tApp {
                let appMatch = snap.appName.localizedCaseInsensitiveContains(tApp)
                    || snap.bundleId.localizedCaseInsensitiveContains(tApp)
                if !appMatch { continue }
            }
            if let tURL {
                guard let sURL = snap.anchorDocURL, !sURL.isEmpty else { continue }
                if !isSameAnchorPage(expected: tURL, live: sURL) && !sURL.localizedCaseInsensitiveContains(tURL) {
                    continue
                }
            }
            if let tWin {
                if !snap.windowTitle.localizedCaseInsensitiveContains(tWin) { continue }
            }
            if let tText {
                let selHit = (snap.selectedText ?? "").localizedCaseInsensitiveContains(tText)
                let fpHit = (snap.elementTextFingerprint ?? "").localizedCaseInsensitiveContains(tText)
                let fp2Hit = (snap.elementSecondaryFingerprint ?? "").localizedCaseInsensitiveContains(tText)
                let ctxHit = snap.autoContext.localizedCaseInsensitiveContains(tText)
                if !selHit && !fpHit && !fp2Hit && !ctxHit { continue }
            }

            var score = 0.0
            if let ts = req.targetTimestamp {
                if ts >= rec.firstSeenTs - 2.0 && ts <= rec.lastSeenTs + 2.5 {
                    score += 60.0
                } else if rec.lastSeenTs <= ts && (ts - rec.lastSeenTs) <= 20.0 {
                    score += 45.0 - (ts - rec.lastSeenTs) * 1.8
                } else {
                    score -= min(50.0, abs(ts - rec.lastSeenTs) * 1.5)
                }
            } else {
                score += max(0.0, 25.0 - (now - rec.lastSeenTs) * 0.25)
            }
            if !(snap.selectedText ?? "").isEmpty {
                score += 18.0
            }
            if let tText, (snap.selectedText ?? "").localizedCaseInsensitiveContains(tText) {
                score += 45.0
            }
            if !(snap.elementTextFingerprint ?? "").isEmpty {
                score += 8.0
            }

            if score > bestScore {
                bestScore = score
                bestRec = rec
            }
        }

        if let best = bestRec, let materialized = materializeAnchor(from: best.snapshot, req: req) {
            return materialized
        }

        // 2. Fallback: find a live open window matching targetApp / targetWindow (or frontmost) and build live or deferred anchor
        return resolveWindowFallbackAnchor(req: req, tApp: tApp, tURL: tURL, tWin: tWin, tText: tText)
    }

    private func materializeAnchor(from hist: AXAnchorSnapshot, req: StickerOpenRequest) -> AXAnchorSnapshot? {
        guard NSRunningApplication(processIdentifier: hist.pid) != nil else { return nil }
        let appEl = createTimedAXApplication(hist.pid)
        wakeElectronAXIfNeeded(appEl)

        var windowEl: AXUIElement? = nil
        var winAxFrame: CGRect? = axCopyFrame(hist.window)
        if winAxFrame != nil {
            windowEl = hist.window
        } else if let resolvedWin = resolveAXWindow(appEl: appEl, matchingBounds: hist.windowAxFrame),
                  let f = axCopyFrame(resolvedWin) {
            windowEl = resolvedWin
            winAxFrame = f
        }
        guard let winEl = windowEl, let winFrame = winAxFrame else { return nil }

        let cgMatch = resolveCGWindow(pid: hist.pid, axFrame: winFrame)
        let winID = cgMatch?.windowID ?? hist.windowID
        let winLayer = cgMatch?.layer ?? hist.windowLayer

        let tURL = cleanOpt(req.targetURL)
        let tWin = cleanOpt(req.targetWindow)
        let tText = cleanOpt(req.targetText)
        let effectiveURL = tURL ?? hist.anchorDocURL
        let effectiveFP = normalizedFingerprint(from: tText) ?? hist.elementTextFingerprint

        let liveTitle = axCopyString(winEl, kAXTitleAttribute as String) ?? ""
        let web = findWebAreaInWindow(winEl)
        let liveURL = axCopyString(winEl, kAXDocumentAttribute as String) ?? web.url

        let urlMatchesNow: Bool = {
            guard let exp = effectiveURL, !exp.isEmpty else { return true }
            guard let live = liveURL, !live.isEmpty else { return false }
            return isSameAnchorPage(expected: exp, live: live)
        }()
        let winMatchesNow: Bool = {
            guard let wf = tWin, !wf.isEmpty else { return true }
            return liveTitle.localizedCaseInsensitiveContains(wf)
        }()

        var liveEl: AXUIElement? = nil
        var liveElFrame: CGRect? = nil
        var liveViewport: AXUIElement? = web.element
        var deferredSub = false

        if urlMatchesNow && winMatchesNow {
            if tText == nil, let oldEl = hist.element, let oldFrame = axCopyFrame(oldEl) {
                liveEl = oldEl
                liveElFrame = oldFrame
                liveViewport = findViewportAncestor(of: oldEl, includeSelf: false) ?? liveViewport
            } else if let fp = effectiveFP, let found = findElementBySnippetInWindow(winEl, snippet: fp),
                      let foundFrame = axCopyFrame(found) {
                let promoted = promoteToSemanticBlock(leaf: found, leafRect: foundFrame, winAxFrame: winFrame)
                liveEl = promoted.element
                liveElFrame = promoted.rect
                liveViewport = findViewportAncestor(of: promoted.element, includeSelf: false) ?? liveViewport
            } else if effectiveFP != nil {
                deferredSub = true
            }
        } else {
            deferredSub = (effectiveFP != nil)
        }

        let anchorRect: CGRect = {
            if let ef = liveElFrame, ef.width <= 420 {
                return axRectToAppKit(ef)
            }
            return hist.anchorRectAppKit
        }()

        return AXAnchorSnapshot(
            pid: hist.pid,
            appName: hist.appName,
            bundleId: hist.bundleId,
            window: winEl,
            windowID: winID,
            windowLayer: winLayer,
            windowTitle: hist.windowTitle,
            windowAxFrame: winFrame,
            windowFrameAppKit: axRectToAppKit(winFrame),
            anchorDocURL: effectiveURL,
            explicitWindowFilter: tWin,
            selectedText: tText ?? hist.selectedText,
            element: liveEl,
            hasDeferredSubElement: deferredSub,
            elementInitialAxFrame: liveElFrame ?? hist.elementInitialAxFrame,
            elementRole: (tText == nil) ? hist.elementRole : nil,
            elementSubrole: (tText == nil) ? hist.elementSubrole : nil,
            elementTextFingerprint: effectiveFP,
            elementSecondaryFingerprint: (tText == nil) ? hist.elementSecondaryFingerprint : nil,
            viewportElement: liveViewport,
            isSensitive: hist.isSensitive,
            anchorRectAppKit: anchorRect,
            autoContext: hist.autoContext
        )
    }

    private func resolveWindowFallbackAnchor(
        req: StickerOpenRequest,
        tApp: String?,
        tURL: String?,
        tWin: String?,
        tText: String?
    ) -> AXAnchorSnapshot? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return captureFrontmostAXAnchor(reqX: req.x, reqY: req.y)
        }

        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var chosen: (pid: pid_t, appName: String, bundleId: String, winEl: AXUIElement, wid: CGWindowID, layer: Int, frame: CGRect, title: String)? = nil

        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            let ownerName = info[kCGWindowOwnerName as String] as? String
            if isSelfOrHelperProcess(pid: pid, ownerName: ownerName) { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard layer >= 0 && layer < 20 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: boundsDict),
                  r.width > 80, r.height > 80 else { continue }
            guard let running = NSRunningApplication(processIdentifier: pid) else { continue }
            let appName = running.localizedName ?? ownerName ?? "App"
            let bundleId = running.bundleIdentifier ?? ""

            if let tApp {
                if !appName.localizedCaseInsensitiveContains(tApp) && !bundleId.localizedCaseInsensitiveContains(tApp) {
                    continue
                }
            } else if let frontPid, pid != frontPid {
                continue
            }

            let appEl = createTimedAXApplication(pid)
            wakeElectronAXIfNeeded(appEl)
            guard let winEl = resolveAXWindow(appEl: appEl, matchingBounds: r) else { continue }
            let title = axCopyString(winEl, kAXTitleAttribute as String) ?? ""
            if let tWin, !title.localizedCaseInsensitiveContains(tWin) {
                continue
            }
            let wid = (info[kCGWindowNumber as String] as? UInt32) ?? kCGNullWindowID
            chosen = (pid, appName, bundleId, winEl, wid, layer, axCopyFrame(winEl) ?? r, title)
            break
        }

        guard let c = chosen else {
            return captureFrontmostAXAnchor(reqX: req.x, reqY: req.y)
        }

        let web = findWebAreaInWindow(c.winEl)
        let liveURL = axCopyString(c.winEl, kAXDocumentAttribute as String) ?? web.url
        let effectiveURL = tURL ?? liveURL
        let effectiveFP = normalizedFingerprint(from: tText)
        let urlMatchesNow: Bool = {
            guard let exp = effectiveURL, !exp.isEmpty else { return true }
            guard let live = liveURL, !live.isEmpty else { return false }
            return isSameAnchorPage(expected: exp, live: live)
        }()

        var liveEl: AXUIElement? = nil
        var liveElFrame: CGRect? = nil
        var deferredSub = false
        if urlMatchesNow, let fp = effectiveFP {
            if let found = findElementBySnippetInWindow(c.winEl, snippet: fp),
               let rf = axCopyFrame(found) {
                let promoted = promoteToSemanticBlock(leaf: found, leafRect: rf, winAxFrame: c.frame)
                liveEl = promoted.element
                liveElFrame = promoted.rect
            } else {
                deferredSub = true
            }
        } else if effectiveFP != nil {
            deferredSub = true
        }

        var ctxLines = [
            "anchor_state: \(deferredSub ? "deferred anchor (waiting for target page/component)" : (liveEl != nil ? "anchored to UI component (follows window & scroll)" : "anchored to window"))",
            "app: \(c.bundleId.isEmpty ? c.appName : "\(c.appName) (\(c.bundleId))")",
        ]
        if !c.title.isEmpty { ctxLines.append("window: \(cleanAXSnippet(c.title, limit: 220))") }
        if let u = effectiveURL, !u.isEmpty { ctxLines.append("url: \(u)") }
        if let tText { ctxLines.append("target_text: \(cleanAXSnippet(tText, limit: 600))") }

        let anchorRect = liveElFrame.map { axRectToAppKit($0) }
            ?? CGRect(x: axRectToAppKit(c.frame).maxX - 420, y: axRectToAppKit(c.frame).maxY - 60, width: 1, height: 1)

        return AXAnchorSnapshot(
            pid: c.pid,
            appName: c.appName,
            bundleId: c.bundleId,
            window: c.winEl,
            windowID: c.wid,
            windowLayer: c.layer,
            windowTitle: cleanAXSnippet(c.title, limit: 220),
            windowAxFrame: c.frame,
            windowFrameAppKit: axRectToAppKit(c.frame),
            anchorDocURL: effectiveURL,
            explicitWindowFilter: tWin,
            selectedText: tText,
            element: liveEl,
            hasDeferredSubElement: deferredSub,
            elementInitialAxFrame: liveElFrame,
            elementRole: nil,
            elementSubrole: nil,
            elementTextFingerprint: effectiveFP,
            elementSecondaryFingerprint: nil,
            viewportElement: liveEl.flatMap { findViewportAncestor(of: $0, includeSelf: false) } ?? web.element,
            isSensitive: false,
            anchorRectAppKit: anchorRect,
            autoContext: ctxLines.joined(separator: "\n")
        )
    }
}

// MARK: - Granola-Style Right-Edge Presence Orb

private final class StickerEdgeOrbModel: ObservableObject {
    @Published var hiddenCount: Int = 0
    @Published var isStreaming: Bool = false
    @Published var tooltip: String = ""
    @Published var isHovered: Bool = false
}

private struct StickerEdgeOrbView: View {
    @ObservedObject var model: StickerEdgeOrbModel

    private var pillWidth: CGFloat {
        let base: CGFloat = model.hiddenCount >= 2 ? 46 : 36
        return base + (model.isHovered ? 3 : 0)
    }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                if model.isStreaming {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
                } else {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                }

                if model.hiddenCount >= 2 {
                    Text("\(model.hiddenCount)")
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .foregroundColor(.primary.opacity(0.9))
                } else if !model.isStreaming {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.primary.opacity(0.85))
                } else {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 7)
            .frame(width: pillWidth, height: 34)
            .background(VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow))
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 15,
                    bottomLeadingRadius: 15,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0,
                    style: .continuous
                )
            )
            .overlay(
                UnevenRoundedRectangle(
                    topLeadingRadius: 15,
                    bottomLeadingRadius: 15,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0,
                    style: .continuous
                )
                .strokeBorder(Color.primary.opacity(model.isHovered ? 0.28 : 0.16), lineWidth: 0.75)
            )
            .animation(.easeOut(duration: 0.12), value: model.isHovered)
        }
        .frame(width: 52, height: 36)
        .help(model.tooltip)
    }
}

private final class EdgeOrbPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class EdgeOrbInteractionOverlay: NSView {
    var onHoverChange: ((Bool) -> Void)?
    var onDragDeltaY: ((CGFloat) -> Void)?
    var onClick: (() -> Void)?

    private var downScreenPt: CGPoint = .zero
    private var lastDragY: CGFloat = 0
    private var didDrag = false
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        downScreenPt = NSEvent.mouseLocation
        lastDragY = downScreenPt.y
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        if !didDrag && abs(cur.y - downScreenPt.y) >= 5.0 {
            didDrag = true
        }
        if didDrag {
            let dy = cur.y - lastDragY
            lastDragY = cur.y
            onDragDeltaY?(dy)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if !didDrag {
            onClick?()
        }
        didDrag = false
    }
}

private final class StickerEdgeIndicatorController {
    private let model = StickerEdgeOrbModel()
    private let panel: EdgeOrbPanel
    private let containerView: NSView
    private var yRatio: CGFloat = 0.36
    private var screenObserver: NSObjectProtocol?
    var onActivate: ((CGRect, NSView) -> Void)?
    var isVisible: Bool { panel.isVisible }

    init() {
        let size = CGSize(width: 52, height: 36)
        let p = EdgeOrbPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSView(frame: CGRect(origin: .zero, size: size))
        let hosting = NSHostingView(rootView: StickerEdgeOrbView(model: model))
        hosting.frame = root.bounds
        hosting.autoresizingMask = [.width, .height]
        root.addSubview(hosting)

        let interaction = EdgeOrbInteractionOverlay(frame: root.bounds)
        interaction.autoresizingMask = [.width, .height]
        root.addSubview(interaction)

        p.contentView = root
        self.panel = p
        self.containerView = root

        interaction.onHoverChange = { [weak self] hovered in
            self?.model.isHovered = hovered
        }
        interaction.onDragDeltaY = { [weak self] dy in
            self?.shiftVertically(by: dy)
        }
        interaction.onClick = { [weak self] in
            guard let self else { return }
            self.onActivate?(self.panel.frame, self.containerView)
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.repositionOnRightEdge()
        }
        repositionOnRightEdge()
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func targetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func repositionOnRightEdge() {
        guard let vf = targetScreen()?.visibleFrame else { return }
        let sz = panel.frame.size
        let x = vf.maxX - sz.width
        let minY = vf.minY + 24
        let maxY = max(minY, vf.maxY - sz.height - 24)
        let y = min(max(vf.minY + vf.height * yRatio, minY), maxY)
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    private func shiftVertically(by dy: CGFloat) {
        guard let vf = targetScreen()?.visibleFrame else { return }
        let sz = panel.frame.size
        let minY = vf.minY + 24
        let maxY = max(minY, vf.maxY - sz.height - 24)
        let newY = min(max(panel.frame.origin.y + dy, minY), maxY)
        if vf.height > 1 {
            yRatio = (newY - vf.minY) / vf.height
        }
        panel.setFrameOrigin(CGPoint(x: vf.maxX - sz.width, y: newY))
    }

    func update(hiddenControllers: [StickerWindowController]) {
        if hiddenControllers.isEmpty {
            hide()
            return
        }
        model.hiddenCount = hiddenControllers.count
        model.isStreaming = hiddenControllers.contains(where: { $0.vm.isStreaming })
        if hiddenControllers.count == 1, let first = hiddenControllers.first {
            let appSuffix = (first.vm.appBadge?.isEmpty == false) ? " (\(first.vm.appBadge!))" : ""
            let statusSuffix = first.vm.isStreaming ? " · Running…" : ""
            model.tooltip = "\(first.vm.title)\(appSuffix)\(statusSuffix) — Click to pop out"
        } else {
            model.tooltip = "\(hiddenControllers.count) hidden Side Chats — Click to choose"
        }
        repositionOnRightEdge()
        if !panel.isVisible {
            panel.alphaValue = 0.0
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                self.panel.animator().alphaValue = 1.0
            }
        }
    }

    func hide() {
        model.hiddenCount = 0
        model.isStreaming = false
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }
}

// MARK: - Floating Sticker Panel

private final class StickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) {
            return true
        }
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])

        let rawChar = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let key: String
        if rawChar.count == 1, let scalar = rawChar.unicodeScalars.first, scalar.isASCII {
            key = rawChar
        } else {
            switch event.keyCode {
            case 0: key = "a"
            case 6: key = "z"
            case 7: key = "x"
            case 8: key = "c"
            case 9: key = "v"
            default: key = rawChar
            }
        }

        var action: Selector? = nil
        var fallbackAction: Selector? = nil
        if flags == .command {
            switch key {
            case "v": action = #selector(NSText.paste(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "x": action = #selector(NSText.cut(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            default: break
            }
        } else if flags == [.command, .shift] {
            switch key {
            case "z": action = Selector(("redo:"))
            case "v":
                action = #selector(NSTextView.pasteAsPlainText(_:))
                fallbackAction = #selector(NSText.paste(_:))
            default: break
            }
        } else if flags == [.command, .option, .shift], key == "v" {
            action = #selector(NSTextView.pasteAsPlainText(_:))
            fallbackAction = #selector(NSText.paste(_:))
        }

        if let act = action {
            if let fr = self.firstResponder, fr.tryToPerform(act, with: self) {
                return true
            }
            if let fb = fallbackAction, let fr = self.firstResponder, fr.tryToPerform(fb, with: self) {
                return true
            }
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                return true
            }
        }
        return false
    }
}

final class StickerWindowController: NSObject, NSWindowDelegate {
    let id: String
    let createdAt = Date()
    let vm: StickerViewModel
    let panel: NSPanel
    private var anchorTracker: AXAnchorTracker?
    private let highlightOverlay = AnchorHighlightOverlay()
    private var isProgrammaticMove = false
    private var visibilityGen: Int = 0
    private(set) var isCurrentlyVisible: Bool = true
    var hasActiveSubElement: Bool { anchorTracker?.hasActiveSubElement ?? false }
    var onStateChanged: (() -> Void)?
    var onClosed: ((String) -> Void)?

    init(
        id: String,
        req: StickerOpenRequest,
        anchor: AXAnchorSnapshot?
    ) {
        self.id = id
        let panelSize = CGSize(width: 390, height: 340)
        let origin = Self.computeInitialOrigin(req: req, anchor: anchor, size: panelSize)

        let title = (req.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? req.title!
            : String(req.prompt.prefix(36))

        self.vm = StickerViewModel(
            id: id,
            title: title,
            appBadge: anchor?.appName,
            isAnchored: anchor != nil && req.anchorMode != "free",
            model: req.model,
            anchorContext: anchor?.autoContext
        )

        let p = StickerPanel(
            contentRect: CGRect(origin: origin, size: panelSize),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: StickerView(vm: vm))
        self.panel = p

        super.init()
        p.delegate = self

        vm.onPinChanged = { [weak self] pinned in
            guard let self else { return }
            if pinned {
                self.visibilityGen += 1
                self.isProgrammaticMove = true
                self.panel.alphaValue = 1.0
                self.panel.orderFront(nil)
                self.isProgrammaticMove = false
                self.isCurrentlyVisible = true
                self.detachAnchor()
                self.onStateChanged?()
            }
        }
        vm.onPinDragPreview = { [weak self] screenPt in
            guard let self else { return }
            if let rect = previewTargetRectAtDropPoint(screenPt) {
                self.highlightOverlay.show(rectAppKit: rect)
            } else {
                self.highlightOverlay.hide()
            }
        }
        vm.onPinDragEnded = { [weak self] in
            self?.highlightOverlay.hide()
        }
        vm.onPinDropRebind = { [weak self] screenPt in
            self?.reanchorAtDropPoint(screenPt)
        }
        vm.onStreamingChanged = { [weak self] _ in
            self?.anchorTracker?.refreshVisibility()
            self?.onStateChanged?()
        }
        vm.onRequestClose = { [weak self] in
            self?.close()
        }

        if let anchor, req.anchorMode != "free" {
            installAnchorTracker(anchor: anchor, origin: origin)
        }

        let startVisible = anchorTracker?.isAnchorCurrentlyVisible ?? true
        self.isCurrentlyVisible = startVisible
        isProgrammaticMove = true
        if startVisible {
            p.alphaValue = 1.0
            p.orderFront(nil)
        } else {
            p.alphaValue = 0.0
        }
        isProgrammaticMove = false
        vm.sendUserMessage(req.prompt, context: req.context, imagePath: req.imagePath)
    }

    private func installAnchorTracker(anchor: AXAnchorSnapshot, origin: CGPoint) {
        anchorTracker?.detach()
        anchorTracker = nil
        let panelSize = panel.frame.size
        let tracker = AXAnchorTracker(
            snapshot: anchor,
            initialStickerOrigin: origin,
            hostPanel: panel,
            clampOrigin: { [weak self] pt in
                Self.clampOrigin(pt, size: self?.panel.frame.size ?? panelSize)
            },
            shouldPreventScrollHide: { [weak self] in
                guard let self else { return false }
                return self.vm.isStreaming || self.panel.isKeyWindow
            }
        )
        tracker.onMove = { [weak self] newOrigin in
            guard let self else { return }
            let clamped = Self.clampOrigin(newOrigin, size: self.panel.frame.size)
            let cur = self.panel.frame.origin
            guard hypot(clamped.x - cur.x, clamped.y - cur.y) >= 0.1 else { return }
            self.isProgrammaticMove = true
            self.panel.setFrameOrigin(clamped)
            self.isProgrammaticMove = false
        }
        tracker.onVisibilityChange = { [weak self] visible in
            guard let self, !self.vm.isPinned else { return }
            self.visibilityGen += 1
            let gen = self.visibilityGen
            self.isCurrentlyVisible = visible
            self.onStateChanged?()
            if visible {
                self.isProgrammaticMove = true
                if !self.panel.isVisible {
                    self.panel.alphaValue = 0.0
                    self.panel.orderFront(nil)
                }
                self.isProgrammaticMove = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    self.panel.animator().alphaValue = 1.0
                }
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.12
                    self.panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self, self.visibilityGen == gen, !self.vm.isPinned else { return }
                    self.isProgrammaticMove = true
                    self.panel.orderOut(nil)
                    self.isProgrammaticMove = false
                })
            }
        }
        tracker.onWindowDestroyed = { [weak self] in
            guard let self, !self.vm.isPinned else { return }
            self.close()
        }
        self.anchorTracker = tracker
    }

    func summonDetachedGlobal(nearOrbFrame orbFrame: CGRect?, cascadeOffset: CGFloat = 0) {
        visibilityGen += 1
        detachAnchor()
        vm.isPinned = true

        let sz = panel.frame.size
        let targetOrigin: CGPoint
        if let orb = orbFrame {
            let raw = CGPoint(
                x: orb.minX - sz.width - 12 - cascadeOffset,
                y: orb.midY - sz.height * 0.5 + cascadeOffset
            )
            targetOrigin = Self.clampOrigin(raw, size: sz)
        } else {
            let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                let raw = CGPoint(x: vf.maxX - sz.width - 24 - cascadeOffset, y: vf.midY - sz.height * 0.5 + cascadeOffset)
                targetOrigin = Self.clampOrigin(raw, size: sz)
            } else {
                targetOrigin = Self.clampOrigin(panel.frame.origin, size: sz)
            }
        }

        isProgrammaticMove = true
        panel.setFrameOrigin(targetOrigin)
        if !panel.isVisible {
            panel.alphaValue = 0.0
            panel.orderFront(nil)
        }
        isProgrammaticMove = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            self.panel.animator().alphaValue = 1.0
        }
        isCurrentlyVisible = true
        onStateChanged?()
    }

    private func reanchorAtDropPoint(_ dropAppKit: CGPoint) {
        highlightOverlay.hide()
        guard let newAnchor = captureAXAnchorAtDropPoint(dropAppKit) else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != newAnchor.pid {
            NSRunningApplication(processIdentifier: newAnchor.pid)?.activate()
        }
        let targetOrigin = Self.clampOrigin(
            CGPoint(x: newAnchor.anchorRectAppKit.maxX + 14, y: newAnchor.anchorRectAppKit.minY - panel.frame.height - 8),
            size: panel.frame.size
        )
        visibilityGen += 1
        isProgrammaticMove = true
        panel.alphaValue = 1.0
        panel.setFrameOrigin(targetOrigin)
        panel.orderFront(nil)
        isProgrammaticMove = false
        isCurrentlyVisible = true

        vm.applyReanchor(appBadge: newAnchor.appName, newContext: newAnchor.autoContext)
        installAnchorTracker(anchor: newAnchor, origin: targetOrigin)
        onStateChanged?()
    }

    func windowDidResignKey(_ notification: Notification) {
        anchorTracker?.refreshVisibility()
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticMove, anchorTracker != nil else { return }
        // Dragging the sticker repositions its relative offset to the anchored window/element (stays anchored; Pin detaches)
        let leftMouseDown = (NSEvent.pressedMouseButtons & 1) != 0
        let pointerOnPanel = panel.frame.insetBy(dx: -48, dy: -48).contains(NSEvent.mouseLocation)
        if leftMouseDown && pointerOnPanel {
            anchorTracker?.handleUserRepositionedSticker(to: panel.frame.origin)
        }
    }

    private func detachAnchor() {
        anchorTracker?.detach()
        anchorTracker = nil
        vm.isAnchored = false
    }

    func close() {
        highlightOverlay.hide()
        detachAnchor()
        vm.cancel()
        isCurrentlyVisible = false
        panel.orderOut(nil)
        panel.close()
        onClosed?(id)
    }

    private static func computeInitialOrigin(req: StickerOpenRequest, anchor: AXAnchorSnapshot?, size: CGSize) -> CGPoint {
        var pt: CGPoint
        if let x = req.x, let y = req.y {
            // CLI coords are top-left screen coords
            let h = primaryScreenHeight()
            pt = CGPoint(x: CGFloat(x) + 14, y: h - CGFloat(y) - size.height - 12)
        } else if let anchor {
            let r = anchor.anchorRectAppKit
            pt = CGPoint(x: r.maxX + 14, y: r.minY - size.height - 8)
        } else {
            let mouse = NSEvent.mouseLocation
            pt = CGPoint(x: mouse.x + 14, y: mouse.y - size.height - 12)
        }
        return clampOrigin(pt, size: size)
    }

    private static func clampOrigin(_ origin: CGPoint, size: CGSize) -> CGPoint {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(origin) }) ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return origin }
        let x = min(max(origin.x, vf.minX + 8), vf.maxX - size.width - 8)
        let y = min(max(origin.y, vf.minY + 8), vf.maxY - size.height - 8)
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Sticker Manager & Unix Socket Server

final class StickerManager: NSObject {
    private var controllers: [String: StickerWindowController] = [:]
    private var latestId: String? = nil
    private var serverFd: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let ipcQueue = DispatchQueue(label: "com.agysense.sticker.ipc")
    private let anchorRecorder = RecentAXAnchorRecorder()
    private lazy var edgeIndicator: StickerEdgeIndicatorController = {
        let ind = StickerEdgeIndicatorController()
        ind.onActivate = { [weak self] orbFrame, anchorView in
            self?.handleEdgeOrbActivated(orbFrame: orbFrame, anchorView: anchorView)
        }
        return ind
    }()
    private var pendingMenuOrbFrame: CGRect? = nil

    private var socketPath: String {
        defaultSenseRootDir() + "/sticker.sock"
    }

    func start() {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            fputs("StickerManager: socket() failed\n", stderr)
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxLen else {
            close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = CChar(bitPattern: pathBytes[i])
                }
                dst[pathBytes.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindRC == 0, listen(fd, 16) == 0 else {
            fputs("StickerManager: bind/listen failed at \(socketPath)\n", stderr)
            close(fd)
            return
        }

        serverFd = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ipcQueue)
        src.setEventHandler { [weak self] in
            self?.acceptClient()
        }
        src.setCancelHandler { [weak self] in
            if let sfd = self?.serverFd, sfd >= 0 {
                close(sfd)
                self?.serverFd = -1
            }
        }
        src.resume()
        acceptSource = src

        DispatchQueue.main.async { [weak self] in
            self?.anchorRecorder.start()
        }
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        unlink(socketPath)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.anchorRecorder.stop()
            self.edgeIndicator.hide()
            for c in Array(self.controllers.values) { c.close() }
            self.controllers.removeAll()
        }
    }

    private func orderedHiddenControllers() -> [StickerWindowController] {
        controllers.values
            .filter { !$0.isCurrentlyVisible }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func refreshEdgeIndicator() {
        edgeIndicator.update(hiddenControllers: orderedHiddenControllers())
    }

    private func handleEdgeOrbActivated(orbFrame: CGRect, anchorView: NSView) {
        let hidden = orderedHiddenControllers()
        guard !hidden.isEmpty else {
            edgeIndicator.hide()
            return
        }
        if hidden.count == 1 {
            hidden[0].summonDetachedGlobal(nearOrbFrame: orbFrame)
            refreshEdgeIndicator()
            return
        }

        pendingMenuOrbFrame = orbFrame
        let menu = NSMenu()
        for c in hidden {
            let statusIcon = c.vm.isStreaming ? "⏳" : "💬"
            let appSuffix = (c.vm.appBadge?.isEmpty == false) ? "  (\(c.vm.appBadge!))" : ""
            let item = NSMenuItem(
                title: "\(statusIcon) \(c.vm.title)\(appSuffix)",
                action: #selector(onSummonMenuItem(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = c.id
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let allItem = NSMenuItem(
            title: "Pop Out All (\(hidden.count))",
            action: #selector(onSummonAllMenuItem(_:)),
            keyEquivalent: ""
        )
        allItem.target = self
        menu.addItem(allItem)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.midY), in: anchorView)
    }

    @objc private func onSummonMenuItem(_ sender: NSMenuItem) {
        guard let sid = sender.representedObject as? String, let ctrl = controllers[sid] else { return }
        ctrl.summonDetachedGlobal(nearOrbFrame: pendingMenuOrbFrame)
        refreshEdgeIndicator()
    }

    @objc private func onSummonAllMenuItem(_ sender: NSMenuItem) {
        let hidden = orderedHiddenControllers()
        for (idx, ctrl) in hidden.enumerated() {
            ctrl.summonDetachedGlobal(nearOrbFrame: pendingMenuOrbFrame, cascadeOffset: CGFloat(idx) * 24.0)
        }
        refreshEdgeIndicator()
    }

    private func acceptClient() {
        guard serverFd >= 0 else { return }
        let clientFd = accept(serverFd, nil, nil)
        guard clientFd >= 0 else { return }

        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(clientFd, &buf, buf.count)
            if n > 0 {
                reqData.append(buf, count: n)
                if buf[0..<n].contains(0x0A) { break }
            } else {
                break
            }
        }

        if reqData.isEmpty {
            close(clientFd)
            return
        }

        guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            sendJSON(fd: clientFd, ["ok": false, "error": "invalid JSON"])
            close(clientFd)
            return
        }

        DispatchQueue.main.async { [weak self] in
            let resp = self?.handleCommand(cmd, obj: obj) ?? ["ok": false, "error": "manager unavailable"]
            self?.ipcQueue.async {
                self?.sendJSON(fd: clientFd, resp)
                close(clientFd)
            }
        }
    }

    private func sendJSON(fd: Int32, _ dict: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: dict, options: []) else { return }
        data.append(0x0A)
        _ = data.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                return write(fd, base, data.count)
            }
            return 0
        }
    }

    private func handleCommand(_ cmd: String, obj: [String: Any]) -> [String: Any] {
        switch cmd {
        case "open":
            guard let prompt = obj["prompt"] as? String, !prompt.isEmpty else {
                return ["ok": false, "error": "missing prompt"]
            }
            let req = StickerOpenRequest(
                prompt: prompt,
                context: obj["context"] as? String,
                imagePath: obj["image"] as? String,
                title: obj["title"] as? String,
                x: obj["x"] as? Double,
                y: obj["y"] as? Double,
                anchorMode: (obj["anchor"] as? String) ?? "auto",
                model: (obj["model"] as? String) ?? "sonnet",
                forceNew: (obj["new"] as? Bool) ?? false,
                targetTimestamp: obj["at"] as? Double,
                targetText: obj["target_text"] as? String,
                targetURL: obj["target_url"] as? String,
                targetWindow: obj["target_window"] as? String,
                targetApp: obj["target_app"] as? String
            )
            // Single unpinned window by default: replace finished unpinned stickers (preserve actively streaming background chats!)
            if !req.forceNew {
                for c in Array(controllers.values) where !c.vm.isPinned && !c.vm.isStreaming {
                    c.close()
                }
            }
            let anchor = (req.anchorMode == "free") ? nil : anchorRecorder.resolveSmartAnchor(req: req)
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            let ctrl = StickerWindowController(id: id, req: req, anchor: anchor)
            ctrl.onStateChanged = { [weak self] in
                self?.refreshEdgeIndicator()
            }
            ctrl.onClosed = { [weak self] closedId in
                self?.controllers.removeValue(forKey: closedId)
                if self?.latestId == closedId {
                    self?.latestId = self?.controllers.keys.first
                }
                self?.refreshEdgeIndicator()
            }
            controllers[id] = ctrl
            latestId = id
            refreshEdgeIndicator()
            return [
                "ok": true,
                "id": id,
                "anchored": ctrl.vm.isAnchored,
                "visible": ctrl.isCurrentlyVisible,
                "app": anchor?.appName ?? "",
            ]

        case "send":
            guard let prompt = obj["prompt"] as? String, !prompt.isEmpty else {
                return ["ok": false, "error": "missing prompt"]
            }
            let targetId = (obj["id"] as? String) ?? latestId
            guard let tid = targetId, let ctrl = controllers[tid] else {
                return ["ok": false, "error": "no active sticker found"]
            }
            if !ctrl.isCurrentlyVisible {
                ctrl.summonDetachedGlobal(nearOrbFrame: nil)
            } else {
                ctrl.panel.orderFront(nil)
            }
            ctrl.vm.sendUserMessage(
                prompt,
                context: obj["context"] as? String,
                imagePath: obj["image"] as? String
            )
            refreshEdgeIndicator()
            return ["ok": true, "id": tid]

        case "stop":
            let targetId = (obj["id"] as? String) ?? latestId
            if let tid = targetId, let ctrl = controllers[tid] {
                ctrl.vm.stopStreaming()
                refreshEdgeIndicator()
                return ["ok": true, "stopped": tid]
            }
            return ["ok": false, "error": "no matching sticker"]

        case "summon":
            let targetId = (obj["id"] as? String) ?? orderedHiddenControllers().first?.id ?? latestId
            if let tid = targetId, let ctrl = controllers[tid] {
                ctrl.summonDetachedGlobal(nearOrbFrame: nil)
                refreshEdgeIndicator()
                return ["ok": true, "summoned": tid, "pinned": ctrl.vm.isPinned, "anchored": ctrl.vm.isAnchored]
            }
            return ["ok": false, "error": "no matching sticker"]

        case "history":
            let lastSec = (obj["last"] as? Double) ?? 120.0
            return ["ok": true, "anchors": anchorRecorder.historyJSON(lastSeconds: lastSec)]

        case "list":
            let items: [[String: Any]] = controllers.values.map { c in
                [
                    "id": c.id,
                    "title": c.vm.title,
                    "app": c.vm.appBadge ?? "",
                    "pinned": c.vm.isPinned,
                    "anchored": c.vm.isAnchored,
                    "sub_element": c.hasActiveSubElement,
                    "visible": c.isCurrentlyVisible,
                    "streaming": c.vm.isStreaming,
                    "session_id": c.vm.sessionId ?? "",
                ]
            }
            return [
                "ok": true,
                "edge_orb_visible": edgeIndicator.isVisible,
                "hidden_count": orderedHiddenControllers().count,
                "stickers": items,
            ]

        case "close":
            if (obj["all"] as? Bool) == true {
                for c in Array(controllers.values) { c.close() }
                refreshEdgeIndicator()
                return ["ok": true, "closed": "all"]
            }
            let targetId = (obj["id"] as? String) ?? latestId
            if let tid = targetId, let ctrl = controllers[tid] {
                ctrl.close()
                refreshEdgeIndicator()
                return ["ok": true, "closed": tid]
            }
            return ["ok": false, "error": "no matching sticker"]

        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                NSApp.terminate(nil)
            }
            return ["ok": true, "quit": true]

        default:
            return ["ok": false, "error": "unknown cmd: \(cmd)"]
        }
    }
}

// MARK: - Standalone Sticker Daemon Entry Point

private final class StickerDaemonAppDelegate: NSObject, NSApplicationDelegate {
    private var manager: StickerManager?
    private var termSource: DispatchSourceSignal?
    private var intSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        try? "\(getpid())\n".write(toFile: kStickerDaemonPidPath, atomically: true, encoding: .utf8)

        setupStickerMainMenu()

        let sm = StickerManager()
        sm.start()
        manager = sm

        signal(SIGTERM, SIG_IGN)
        let ts = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        ts.setEventHandler { NSApp.terminate(nil) }
        ts.resume()
        termSource = ts

        signal(SIGINT, SIG_IGN)
        let isrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        isrc.setEventHandler { NSApp.terminate(nil) }
        isrc.resume()
        intSource = isrc
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager?.stop()
        unlink(kStickerDaemonPidPath)
    }

    private func setupStickerMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit AgySticker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let pastePlainItem = editMenu.addItem(
            withTitle: "Paste and Match Style",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "V"
        )
        pastePlainItem.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }
}

func runStickerDaemon() {
    signal(SIGPIPE, SIG_IGN)
    signal(SIGHUP, SIG_IGN)
    _ = setsid()
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = StickerDaemonAppDelegate()
    app.delegate = delegate
    app.run()
}
