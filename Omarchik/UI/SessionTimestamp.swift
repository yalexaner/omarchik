import Foundation

enum SessionTimestamp {
    static func label(
        for date: Date, now: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent
    ) -> String {
        let age = now.timeIntervalSince(date)
        guard age.isFinite, age >= 60 else { return "now" }
        if age < 3_600 { return "\(Int(age / 60))m" }
        if age < 86_400 {
            let minutes = Int(age / 60)
            let hours = minutes / 60
            let remainder = minutes % 60
            return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
        }
        if age < 7 * 86_400 { return "\(Int(age / 86_400))d" }
        let format = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(
            .abbreviated)
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(sameYear ? format.day() : format.year())
    }
}
