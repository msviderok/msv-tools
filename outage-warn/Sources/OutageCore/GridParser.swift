import CoreGraphics
import Foundation
import ImageIO

public enum GridParser {
    public enum ParseError: LocalizedError {
        case invalidImage, missingGrid

        public var errorDescription: String? {
            switch self {
            case .invalidImage: "The schedule image could not be opened."
            case .missingGrid: "The schedule image grid could not be recognized."
            }
        }
    }

    public static func parse(_ data: Data) throws -> ScheduleGrid {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width >= 48, image.height >= 12,
              image.width <= 8192, image.height <= 4096 else { throw ParseError.invalidImage }

        let width = image.width
        let height = image.height
        let stride = width * 4
        var pixels = [UInt8](repeating: 255, count: stride * height)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw ParseError.invalidImage }

        func isBlack(_ x: Int, _ y: Int) -> Bool {
            let p = y * stride + x * 4
            return pixels[p] < 65 && pixels[p + 1] < 65 && pixels[p + 2] < 65
        }

        let horizontal = lineCenters(in: 0..<height) { y in
            (0..<width).count(where: { isBlack($0, y) }) > width * 7 / 10
        }
        guard horizontal.count >= 22 else { throw ParseError.missingGrid }
        let rowEdges = Array(horizontal[4..<22])
        let queueRows = (0..<12).map { $0 / 2 * 3 + $0 % 2 }
        let rowHeights = queueRows.map { rowEdges[$0 + 1] - rowEdges[$0] }
        let typicalHeight = Double(rowHeights.reduce(0, +)) / 12
        guard typicalHeight >= 5, rowHeights.allSatisfy({
            abs(Double($0) - typicalHeight) <= typicalHeight * 0.25
        }) else { throw ParseError.missingGrid }

        let body = rowEdges[0]..<rowEdges[17]
        let vertical = lineCenters(in: 0..<width) { x in
            body.count(where: { isBlack(x, $0) }) > body.count * 7 / 10
        }
        guard vertical.count >= 26 else { throw ParseError.missingGrid }
        let hourEdges = Array(vertical.dropLast().suffix(25))
        let typicalWidth = Double(hourEdges[24] - hourEdges[0]) / 24
        guard typicalWidth >= 8, zip(hourEdges, hourEdges.dropFirst()).allSatisfy({ left, right in
            abs(Double(right - left) - typicalWidth) <= typicalWidth * 0.15
        }) else { throw ParseError.missingGrid }

        let rows = queueRows.map { top in
            let y = (rowEdges[top] + rowEdges[top + 1]) / 2
            return (0..<48).map { slot in
                let left = hourEdges[slot / 2]
                let columnWidth = hourEdges[slot / 2 + 1] - left
                let x = left + columnWidth * (slot % 2 == 0 ? 1 : 3) / 4
                var colored = 0
                for sampleY in (y - 1)...(y + 1) {
                    for sampleX in (x - 1)...(x + 1) {
                        let p = sampleY * stride + sampleX * 4
                        if min(pixels[p], pixels[p + 1], pixels[p + 2]) < 220 { colored += 1 }
                    }
                }
                return colored >= 5
            }
        }
        return ScheduleGrid(rows: rows)
    }

    private static func lineCenters(in range: Range<Int>, where isLine: (Int) -> Bool) -> [Int] {
        var centers: [Int] = []
        var first: Int?
        for index in range {
            if isLine(index) {
                first = first ?? index
            } else if let start = first {
                centers.append((start + index - 1) / 2)
                first = nil
            }
        }
        if let first { centers.append((first + range.upperBound - 1) / 2) }
        return centers
    }
}
