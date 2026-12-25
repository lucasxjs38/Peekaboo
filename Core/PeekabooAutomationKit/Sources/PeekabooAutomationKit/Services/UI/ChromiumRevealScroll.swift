import ApplicationServices
import CoreGraphics
import Foundation
import PeekabooFoundation

/// Background scroll for Chromium/Electron windows through accessibility.
///
/// Chromium drops background wheel events, so scrolling without fronting the window reveals
/// content just past the scroll container's edge with `AXScrollToVisible` on the element there.
/// Mirrors the approach CUA's cua-driver documents.
enum ChromiumRevealScroll {
    static func scroll(
        pid: pid_t,
        at point: CGPoint,
        direction: ScrollDirection,
        units: Int) -> Int
    {
        guard BackgroundOnlyPolicy.isEnabled, units > 0 else { return 0 }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let start = hit,
              let container = self.container(above: start),
              let containerFrame = self.frame(of: container),
              !containerFrame.isEmpty
        else { return 0 }

        var moved = 0
        for _ in 0..<min(units, 20) {
            guard let before = self.frame(of: start),
                  let candidate = self.candidate(in: container, containerFrame: containerFrame, direction: direction),
                  AXUIElementPerformAction(candidate, "AXScrollToVisible" as CFString) == .success
            else { break }
            usleep(150_000)
            guard let after = self.frame(of: start), after != before else { break }
            moved += 1
        }
        return moved
    }

    private static func container(above element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = element
        var depth = 0
        while let node = current, depth < 12 {
            let role = (self.attribute(node, kAXRoleAttribute as String) as? String) ?? ""
            if role == "AXScrollArea" || role == "AXWebArea" { return node }
            current = self.attribute(node, kAXParentAttribute as String).map { unsafeDowncast($0, to: AXUIElement.self) }
            depth += 1
        }
        return nil
    }

    private static func candidate(
        in container: AXUIElement,
        containerFrame: CGRect,
        direction: ScrollDirection) -> AXUIElement?
    {
        var best: (element: AXUIElement, score: CGFloat)?
        var visited = 0
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard depth < 24, visited < 1200 else { return }
            visited += 1
            if let f = self.frame(of: element), f.width > 0, f.height > 0, f != containerFrame {
                var score: CGFloat?
                switch direction {
                case .down:
                    if f.maxX > containerFrame.minX, f.minX < containerFrame.maxX, f.minY >= containerFrame.maxY - 2 {
                        score = f.minY
                    }
                case .up:
                    if f.maxX > containerFrame.minX, f.minX < containerFrame.maxX, f.maxY <= containerFrame.minY + 2 {
                        score = -f.maxY
                    }
                case .right:
                    if f.maxY > containerFrame.minY, f.minY < containerFrame.maxY, f.minX >= containerFrame.maxX - 2 {
                        score = f.minX
                    }
                case .left:
                    if f.maxY > containerFrame.minY, f.minY < containerFrame.maxY, f.maxX <= containerFrame.minX + 2 {
                        score = -f.maxX
                    }
                }
                if let score, best == nil || score < best!.score {
                    best = (element, score)
                }
            }
            for child in self.children(of: element) {
                walk(child, depth + 1)
            }
        }
        walk(container, 0)
        return best?.element
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        (self.attribute(element, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let p = self.attribute(element, kAXPositionAttribute as String),
              let s = self.attribute(element, kAXSizeAttribute as String),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &origin)
        AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
