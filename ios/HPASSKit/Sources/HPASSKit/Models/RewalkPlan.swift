import Foundation

/// The split is assigned before recording. Blind evaluation sessions never count as survey evidence.
public enum RewalkRole: String, CaseIterable, Codable {
    case base, evidence, blind

    public var kind: String { self == .blind ? "live" : "survey" }
}

public enum RewalkDirection: String, CaseIterable, Codable {
    case forward, reverse

    public var opposite: Self { self == .forward ? .reverse : .forward }
}

public enum RewalkDayPart: String, CaseIterable, Codable {
    case morning, afternoon

    /// Local noon starts the second half of the day.
    public init(date: Date, calendar: Calendar = .current) {
        self = calendar.component(.hour, from: date) < 12 ? .morning : .afternoon
    }
}

public enum RewalkStatus: String, CaseIterable, Codable {
    case todo, done
}

public struct RewalkWalk: Codable, Equatable, Identifiable {
    public let id: UUID
    public let role: RewalkRole
    public let direction: RewalkDirection
    public fileprivate(set) var status: RewalkStatus = .todo
    /// Start of the recorded session, not the time at which the notes were entered.
    public fileprivate(set) var date: Date?
    /// Gregorian YYYY-MM-DD at the site, fixed at recording (even if viewed in another time zone).
    public fileprivate(set) var localDay: String?
    public fileprivate(set) var dayPart: RewalkDayPart?
    public fileprivate(set) var sessionID: String?
    public fileprivate(set) var notes: String = ""
    public fileprivate(set) var tags: [String] = []

    fileprivate init(role: RewalkRole, direction: RewalkDirection) {
        self.id = UUID()
        self.role = role
        self.direction = direction
    }
}

/// A local checklist for one named route/segment, not a scoring or map-update rule.
public struct RewalkPlan: Codable, Equatable, Identifiable {
    public static let requiredEvidenceDays = 3
    public static let requiredEvidenceWalks = 4

    public let id: UUID
    public let route: String
    public let segment: String
    public private(set) var walks: [RewalkWalk]

    public init(route: String, segment: String, firstDirection: RewalkDirection = .forward) {
        self.id = UUID()
        self.route = route
        self.segment = segment
        let roles: [RewalkRole] = [.base] + Array(repeating: .evidence, count: Self.requiredEvidenceWalks) + [.blind]
        walks = roles.enumerated().map { i, role in
            RewalkWalk(role: role, direction: i.isMultiple(of: 2) ? firstDirection : firstDirection.opposite)
        }
    }

    public var nextWalk: RewalkWalk? { walks.first { $0.status == .todo } }
    public var doneCount: Int { walks.filter { $0.status == .done }.count }
    public var dayCount: Int { Set(walks.compactMap(\.localDay)).count }

    private var evidence: [RewalkWalk] { walks.filter { $0.role == .evidence && $0.status == .done } }
    private var evidenceDays: Set<String> { Set(evidence.compactMap(\.localDay)) }
    public var evidenceDayCount: Int { evidenceDays.count }
    public var evidenceDayParts: Set<RewalkDayPart> { Set(evidence.compactMap(\.dayPart)) }
    public var isComplete: Bool {
        nextWalk == nil && evidence.count >= Self.requiredEvidenceWalks
            && evidenceDayCount >= Self.requiredEvidenceDays && evidenceDayParts.count == RewalkDayPart.allCases.count
    }

    /// Protect the fixed evidence budget before starting: after this walk, can the remaining
    /// slots still cover the missing dates and both halves of the day? Other roles cannot help.
    public func reasonCannotStart(at date: Date, calendar: Calendar = .current) -> String? {
        guard let nextWalk else { return "本段复走已完成。" }
        guard nextWalk.role == .evidence else { return nil }
        let remaining = walks.filter { $0.role == .evidence && $0.status == .todo }.count - 1
        let dates = evidenceDays.union([Self.dayKey(date, calendar: calendar)])
        let parts = evidenceDayParts.union([RewalkDayPart(date: date, calendar: calendar)])
        var needs: [String] = []
        if dates.count + remaining < Self.requiredEvidenceDays { needs.append("尚未走过的新日期") }
        if parts.count + remaining < RewalkDayPart.allCases.count {
            needs.append(parts.contains(.morning) ? "下午" : "上午")
        }
        return needs.isEmpty ? nil : "为保留跨日、跨时段的独立证据，请改在" + needs.joined(separator: "的") + "复走。"
    }

    /// Call only after the existing recorder has saved this session. Pass its actual start
    /// date to agree with preflight, including when a walk crosses noon or midnight.
    public mutating func complete(walkID: UUID, sessionID: String, date: Date, notes: String = "",
                                  tags: [String] = [], calendar: Calendar = .current) throws {
        guard let i = walks.firstIndex(where: { $0.status == .todo }), walks[i].id == walkID
        else { throw RecordError("这不是当前待走的趟次。") }
        let session = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !session.isEmpty else { throw RecordError("缺少已保存的会话编号。") }
        guard !walks.contains(where: { $0.sessionID == session }) else { throw RecordError("同一个会话不能用于两趟复走。") }
        if let reason = reasonCannotStart(at: date, calendar: calendar) { throw RecordError(reason) }
        walks[i].date = date
        walks[i].localDay = Self.dayKey(date, calendar: calendar)
        walks[i].dayPart = RewalkDayPart(date: date, calendar: calendar)
        walks[i].sessionID = session
        walks[i].notes = notes
        walks[i].tags = tags
        walks[i].status = .done
    }

    private static func dayKey(_ date: Date, calendar: Calendar) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let c = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    private struct RecordError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
