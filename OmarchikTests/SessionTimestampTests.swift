import Foundation
import Testing

@testable import Omarchik

struct SessionTimestampTests {
    private let locale = Locale(identifier: "en_US")

    @Test(arguments: [
        (-30.0, "now"), (0.0, "now"), (59.0, "now"), (60.0, "1m"), (180.0, "3m"),
        (3_599.0, "59m"), (3_600.0, "1h"), (4_740.0, "1h 19m"), (7_200.0, "2h"),
        (86_399.0, "23h 59m"), (86_400.0, "1d"), (172_800.0, "2d"), (604_799.0, "6d"),
        (604_800.0, "Dec 12")
    ])
    func formatsBoundaries(_ age: Double, _ expected: String) throws {
        let calendar = try utcCalendar()
        let now = try makeDate(year: 2026, day: 19, calendar: calendar)
        let date = now.addingTimeInterval(-age)
        #expect(SessionTimestamp.label(for: date, now: now, calendar: calendar, locale: locale) == expected)
    }

    @Test func datesInOlderCalendarYearsShowMonthAndYear() throws {
        let calendar = try utcCalendar()
        let now = try makeDate(year: 2026, day: 19, calendar: calendar)
        let previousYear = try makeDate(year: 2025, day: 12, calendar: calendar)
        #expect(SessionTimestamp.label(for: previousYear, now: now, calendar: calendar, locale: locale) == "Dec 2025")
        let january = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 5)))
        let eightDaysBefore = january.addingTimeInterval(-8 * 86_400)
        #expect(
            SessionTimestamp.label(for: eightDaysBefore, now: january, calendar: calendar, locale: locale) == "Dec 2025"
        )
        let twoDaysBefore = january.addingTimeInterval(-2 * 86_400)
        #expect(SessionTimestamp.label(for: twoDaysBefore, now: january, calendar: calendar, locale: locale) == "2d")
    }

    private func utcCalendar() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        return calendar
    }

    private func makeDate(year: Int, day: Int, calendar: Calendar) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: year, month: 12, day: day, hour: 12)))
    }
}
