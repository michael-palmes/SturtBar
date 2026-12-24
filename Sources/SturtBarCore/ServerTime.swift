import Foundation

enum ServerTime {
    static let maximumRetryDelay: TimeInterval = 24 * 60 * 60
    static let maximumResetLead: TimeInterval = 366 * 24 * 60 * 60

    static func retryDate(_ date: Date, now: Date) -> Date {
        min(date, now.addingTimeInterval(self.maximumRetryDelay))
    }

    static func resetDate(_ date: Date?, now: Date) -> Date? {
        guard let date, date.timeIntervalSince(now) <= self.maximumResetLead else { return nil }
        return date
    }
}
