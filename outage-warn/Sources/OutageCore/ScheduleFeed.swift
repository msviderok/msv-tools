import Foundation

public struct ScheduleSnapshot: Codable, Sendable {
    public let day: Date
    public let today: ScheduleGrid?
    public let tomorrow: ScheduleGrid?
    public let lastUpdated: Date
    fileprivate let images: [CachedImage]

    public func grid(on date: Date) -> ScheduleGrid? {
        let calendar = Kyiv.calendar
        if calendar.isDate(date, inSameDayAs: day) { return today }
        let nextDay = calendar.date(byAdding: .day, value: 1, to: day)!
        if calendar.isDate(date, inSameDayAs: nextDay) { return tomorrow }
        return nil
    }

    public func changes(from previous: Self, for queue: String) -> (today: Bool, tomorrow: Bool) {
        let calendar = Kyiv.calendar
        let nextDay = calendar.date(byAdding: .day, value: 1, to: day)!
        let previousLastDay = calendar.date(byAdding: .day, value: 1, to: previous.day)!
        func changed(on date: Date) -> Bool {
            guard previous.day <= date, date <= previousLastDay else { return false }
            let before = previous.grid(on: date)?.slots(for: queue) ?? []
            let after = grid(on: date)?.slots(for: queue) ?? []
            return before.enumerated().compactMap { $0.element ? $0.offset : nil }
                != after.enumerated().compactMap { $0.element ? $0.offset : nil }
        }
        return (changed(on: day), changed(on: nextDay))
    }
}

fileprivate struct ImageRevision: Codable, Hashable {
    let path: String
    let date: String?
}

fileprivate struct CachedImage: Codable, Sendable {
    let revision: ImageRevision
    let day: Date
    let grid: ScheduleGrid
}

public actor ScheduleFeed {
    private static let origin = URL(string: "https://api-outage-zakarpat-energy.inneti.net")!
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func fetch(previous: ScheduleSnapshot?, force: Bool = false) async throws -> ScheduleSnapshot {
        let options = try JSONDecoder().decode(
            Options.self, from: await download(Self.origin.appending(path: "api/options"))
        )
        let todayOption = try options.entry("pw_gpv_image_today")
        let tomorrowOption = try options.entry("pw_gpv_image_tomorrow")
        let day = Kyiv.calendar.startOfDay(for: Date())
        let nextDay = Kyiv.calendar.date(byAdding: .day, value: 1, to: day)!
        let priorImages = previous?.images ?? []
        let today = try await image(todayOption.revision, on: day, cached: priorImages, force: force)
        let tomorrow = try await image(tomorrowOption.revision, on: nextDay, cached: priorImages, force: force)
        let current = [today, tomorrow].compactMap { $0 }
        var images = current
        for item in priorImages where !images.contains(where: { $0.revision == item.revision }) {
            images.append(item)
        }
        let sync = options.members.first { $0.key == "successful_last_synk" }?.date
        let timestamp = sync.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        } ?? .now
        return ScheduleSnapshot(
            day: day, today: today?.grid, tomorrow: tomorrow?.grid,
            lastUpdated: timestamp, images: Array(images.prefix(6))
        )
    }

    private func image(
        _ revision: ImageRevision?, on day: Date, cached: [CachedImage], force: Bool
    ) async throws -> CachedImage? {
        guard let revision else { return nil }
        if let existing = cached.first(where: { $0.revision == revision }) {
            // The server can retain yesterday's image while rotating today's options.
            if existing.day != day { return cached.first { $0.day == day } }
            if !force { return existing }
        }
        guard revision.path.hasPrefix("/media/"),
              let url = URL(string: revision.path, relativeTo: Self.origin)?.absoluteURL,
              url.host == Self.origin.host else { throw FeedError.invalidImagePath }
        let grid = try GridParser.parse(await download(url))
        return CachedImage(revision: revision, day: day, grid: grid)
    }

    private func download(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw FeedError.badResponse
        }
        return data
    }

    private struct Options: Decodable {
        let members: [Entry]

        enum CodingKeys: String, CodingKey { case members = "hydra:member" }

        func entry(_ key: String) throws -> Entry {
            guard let entry = members.first(where: { $0.key == key }) else { throw FeedError.missingOption }
            return entry
        }

        struct Entry: Decodable {
            let key: String
            let value: String?
            let date: String?

            var revision: ImageRevision? {
                guard let value, !value.isEmpty else { return nil }
                return ImageRevision(path: value, date: date)
            }

            enum CodingKeys: String, CodingKey {
                case key = "option_key"
                case value, date
            }
        }
    }

    private enum FeedError: LocalizedError {
        case badResponse, missingOption, invalidImagePath

        var errorDescription: String? {
            switch self {
            case .badResponse: "The schedule server could not be reached."
            case .missingOption: "The schedule server omitted a required option."
            case .invalidImagePath: "The schedule server returned an invalid image path."
            }
        }
    }
}
