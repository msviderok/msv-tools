import AppKit
import CoreGraphics
import Foundation

struct DisplayInfo: Sendable, Equatable {
    let hasExternalDisplay: Bool
    let externalDisplayName: String
    let externalBounds: CGRect?
    let builtInBounds: CGRect?
}

final class DisplayManager: @unchecked Sendable {
    static let shared = DisplayManager()

    func currentInfo() -> DisplayInfo {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else {
            return DisplayInfo(hasExternalDisplay: false, externalDisplayName: "", externalBounds: nil, builtInBounds: nil)
        }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)

        var externalBounds: CGRect?
        var externalID: CGDirectDisplayID?
        var builtInBounds: CGRect?

        for id in displays {
            let bounds = CGDisplayBounds(id)
            if CGDisplayIsBuiltin(id) != 0 {
                builtInBounds = bounds
            } else if externalBounds == nil {
                externalBounds = bounds
                externalID = id
            }
        }

        var externalName = "External Display"
        if let extID = externalID {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   num.uint32Value == extID {
                    externalName = screen.localizedName
                    break
                }
            }
        }

        return DisplayInfo(
            hasExternalDisplay: externalBounds != nil,
            externalDisplayName: externalName,
            externalBounds: externalBounds,
            builtInBounds: builtInBounds
        )
    }

    func clamp(_ point: CGPoint, lockedToTV: Bool) -> CGPoint {
        if lockedToTV, let tv = currentInfo().externalBounds {
            return CGPoint(
                x: min(max(point.x, tv.minX + 1), tv.maxX - 1),
                y: min(max(point.y, tv.minY + 1), tv.maxY - 1)
            )
        }

        // Clamp to the union of all active displays
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return point }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)

        // If point is already inside any display, keep it as-is
        for id in displays {
            let b = CGDisplayBounds(id)
            if b.contains(point) { return point }
        }

        // Otherwise clamp to the nearest display
        var bestPoint = point
        var bestDist = CGFloat.greatestFiniteMagnitude
        for id in displays {
            let b = CGDisplayBounds(id)
            let cx = min(max(point.x, b.minX + 1), b.maxX - 1)
            let cy = min(max(point.y, b.minY + 1), b.maxY - 1)
            let dist = hypot(cx - point.x, cy - point.y)
            if dist < bestDist {
                bestDist = dist
                bestPoint = CGPoint(x: cx, y: cy)
            }
        }
        return bestPoint
    }
}
