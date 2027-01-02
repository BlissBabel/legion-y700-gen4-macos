// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

/// Keyboard-only appearance mode (does not alter system-wide macOS dark mode).
enum KeyboardAppearanceMode: String, Codable, CaseIterable, Sendable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"
    case custom = "自定义时间"
    case solar = "日出日落"

    var shortTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        case .custom: return "自定义"
        case .solar: return "日出日落"
        }
    }
}

/// Representative geographic coordinates inferred offline from system timezone & region.
struct SolarRegion: Equatable, Sendable {
    let name: String
    let latitude: Double   // degrees North (+), South (-)
    let longitude: Double  // degrees East (+), West (-)
    let sourceLabel: String
}

/// Keep the actual instants: one solar day can span two local calendar dates.
enum SolarCycle: Equatable, Sendable {
    case regular(sunrise: Date, sunset: Date)
    case polarDay
    case polarNight
}

enum AppearanceSchedule {
    static let defaultDarkStartMinutes = 19 * 60 // 19:00
    static let defaultDarkEndMinutes = 7 * 60    // 07:00

    static func clampMinutes(_ value: Int) -> Int {
        let mod = value % 1440
        return mod < 0 ? mod + 1440 : mod
    }

    static func formatMinutes(_ minutes: Int) -> String {
        let clamped = clampMinutes(minutes)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func minuteOfDay(for date: Date, in timeZone: TimeZone) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    /// Evaluates whether a minute-of-day falls inside `[start, end)` (supports midnight wrap).
    static func isMinute(_ minute: Int, inRangeFrom start: Int, to end: Int) -> Bool {
        let m = clampMinutes(minute)
        let s = clampMinutes(start)
        let e = clampMinutes(end)
        if s == e { return false }
        if s < e {
            return m >= s && m < e
        } else {
            // Wraps past midnight, e.g. 19:00 -> 07:00
            return m >= s || m < e
        }
    }

    // MARK: - System Region & TimeZone -> Representative Coordinates (100% offline, no GPS)

    private struct ZoneCoord {
        let name: String
        let lat: Double
        let lon: Double
        let regionCode: String
    }

    private static let timezoneTable: [String: ZoneCoord] = [
        // Greater China
        "Asia/Shanghai":      ZoneCoord(name: "中国 · 上海/东八区", lat: 31.23, lon: 121.47, regionCode: "CN"),
        "Asia/Chongqing":     ZoneCoord(name: "中国 · 重庆",       lat: 29.56, lon: 106.55, regionCode: "CN"),
        "Asia/Chungking":     ZoneCoord(name: "中国 · 重庆",       lat: 29.56, lon: 106.55, regionCode: "CN"),
        "Asia/Harbin":        ZoneCoord(name: "中国 · 哈尔滨",     lat: 45.80, lon: 126.53, regionCode: "CN"),
        "Asia/Urumqi":        ZoneCoord(name: "中国 · 乌鲁木齐",   lat: 43.83, lon: 87.62,  regionCode: "CN"),
        "Asia/Kashgar":       ZoneCoord(name: "中国 · 喀什",       lat: 39.47, lon: 75.99,  regionCode: "CN"),
        "Asia/Hong_Kong":     ZoneCoord(name: "中国香港",          lat: 22.32, lon: 114.17, regionCode: "HK"),
        "Asia/Macau":         ZoneCoord(name: "中国澳门",          lat: 22.20, lon: 113.54, regionCode: "MO"),
        "Asia/Taipei":        ZoneCoord(name: "中国台北",          lat: 25.03, lon: 121.57, regionCode: "TW"),
        // East & Southeast Asia
        "Asia/Tokyo":         ZoneCoord(name: "日本 · 东京",       lat: 35.68, lon: 139.69, regionCode: "JP"),
        "Asia/Seoul":         ZoneCoord(name: "韩国 · 首尔",       lat: 37.57, lon: 126.98, regionCode: "KR"),
        "Asia/Singapore":     ZoneCoord(name: "新加坡",            lat: 1.35,  lon: 103.82, regionCode: "SG"),
        "Asia/Kuala_Lumpur":  ZoneCoord(name: "马来西亚 · 吉隆坡", lat: 3.14,  lon: 101.69, regionCode: "MY"),
        "Asia/Bangkok":       ZoneCoord(name: "泰国 · 曼谷",       lat: 13.76, lon: 100.50, regionCode: "TH"),
        "Asia/Ho_Chi_Minh":   ZoneCoord(name: "越南 · 胡志明市",   lat: 10.82, lon: 106.63, regionCode: "VN"),
        "Asia/Manila":        ZoneCoord(name: "菲律宾 · 马尼拉",   lat: 14.60, lon: 120.98, regionCode: "PH"),
        "Asia/Jakarta":       ZoneCoord(name: "印尼 · 雅加达",     lat: -6.21, lon: 106.85, regionCode: "ID"),
        "Asia/Kolkata":       ZoneCoord(name: "印度 · 新德里",     lat: 28.61, lon: 77.21,  regionCode: "IN"),
        "Asia/Dubai":         ZoneCoord(name: "阿联酋 · 迪拜",     lat: 25.20, lon: 55.27,  regionCode: "AE"),
        // Oceania
        "Australia/Sydney":   ZoneCoord(name: "澳大利亚 · 悉尼",   lat: -33.87, lon: 151.21, regionCode: "AU"),
        "Australia/Melbourne":ZoneCoord(name: "澳大利亚 · 墨尔本", lat: -37.81, lon: 144.96, regionCode: "AU"),
        "Australia/Brisbane": ZoneCoord(name: "澳大利亚 · 布里斯班",lat: -27.47, lon: 153.03, regionCode: "AU"),
        "Australia/Perth":    ZoneCoord(name: "澳大利亚 · 珀斯",   lat: -31.95, lon: 115.86, regionCode: "AU"),
        "Pacific/Auckland":   ZoneCoord(name: "新西兰 · 奥克兰",   lat: -36.85, lon: 174.76, regionCode: "NZ"),
        // Europe
        "Europe/London":      ZoneCoord(name: "英国 · 伦敦",       lat: 51.51, lon: -0.13,  regionCode: "GB"),
        "Europe/Paris":       ZoneCoord(name: "法国 · 巴黎",       lat: 48.86, lon: 2.35,   regionCode: "FR"),
        "Europe/Berlin":      ZoneCoord(name: "德国 · 柏林",       lat: 52.52, lon: 13.40,  regionCode: "DE"),
        "Europe/Amsterdam":   ZoneCoord(name: "荷兰 · 阿姆斯特丹", lat: 52.37, lon: 4.90,   regionCode: "NL"),
        "Europe/Zurich":      ZoneCoord(name: "瑞士 · 苏黎世",     lat: 47.37, lon: 8.54,   regionCode: "CH"),
        "Europe/Madrid":      ZoneCoord(name: "西班牙 · 马德里",   lat: 40.42, lon: -3.70,  regionCode: "ES"),
        "Europe/Rome":        ZoneCoord(name: "意大利 · 罗马",     lat: 41.90, lon: 12.50,  regionCode: "IT"),
        "Europe/Stockholm":   ZoneCoord(name: "瑞典 · 斯德哥尔摩", lat: 59.33, lon: 18.07,  regionCode: "SE"),
        "Europe/Warsaw":      ZoneCoord(name: "波兰 · 华沙",       lat: 52.23, lon: 21.01,  regionCode: "PL"),
        "Europe/Moscow":      ZoneCoord(name: "俄罗斯 · 莫斯科",   lat: 55.76, lon: 37.62,  regionCode: "RU"),
        "Europe/Istanbul":    ZoneCoord(name: "土耳其 · 伊斯坦布尔",lat: 41.01, lon: 28.98,  regionCode: "TR"),
        // Americas
        "America/New_York":   ZoneCoord(name: "美国 · 纽约",       lat: 40.71, lon: -74.01, regionCode: "US"),
        "America/Chicago":    ZoneCoord(name: "美国 · 芝加哥",     lat: 41.88, lon: -87.63, regionCode: "US"),
        "America/Denver":     ZoneCoord(name: "美国 · 丹佛",       lat: 39.74, lon: -104.99,regionCode: "US"),
        "America/Phoenix":    ZoneCoord(name: "美国 · 菲尼克斯",   lat: 33.45, lon: -112.07,regionCode: "US"),
        "America/Los_Angeles":ZoneCoord(name: "美国 · 洛杉矶",     lat: 34.05, lon: -118.24,regionCode: "US"),
        "America/Anchorage":  ZoneCoord(name: "美国 · 安克雷奇",   lat: 61.22, lon: -149.90,regionCode: "US"),
        "Pacific/Honolulu":   ZoneCoord(name: "美国 · 檀香山",     lat: 21.31, lon: -157.86,regionCode: "US"),
        "America/Toronto":    ZoneCoord(name: "加拿大 · 多伦多",   lat: 43.65, lon: -79.38, regionCode: "CA"),
        "America/Vancouver":  ZoneCoord(name: "加拿大 · 温哥华",   lat: 49.28, lon: -123.12,regionCode: "CA"),
        "America/Mexico_City":ZoneCoord(name: "墨西哥 · 墨西哥城", lat: 19.43, lon: -99.13, regionCode: "MX"),
        "America/Sao_Paulo":  ZoneCoord(name: "巴西 · 圣保罗",     lat: -23.55,lon: -46.63, regionCode: "BR"),
    ]

    private static let regionTable: [String: (name: String, lat: Double, lon: Double)] = [
        "CN": ("中国大陆",   31.23, 121.47),
        "HK": ("中国香港",   22.32, 114.17),
        "MO": ("中国澳门",   22.20, 113.54),
        "TW": ("中国台湾",   25.03, 121.57),
        "JP": ("日本",       35.68, 139.69),
        "KR": ("韩国",       37.57, 126.98),
        "SG": ("新加坡",      1.35, 103.82),
        "MY": ("马来西亚",    3.14, 101.69),
        "TH": ("泰国",       13.76, 100.50),
        "VN": ("越南",       21.03, 105.85),
        "PH": ("菲律宾",     14.60, 120.98),
        "ID": ("印度尼西亚", -6.21, 106.85),
        "IN": ("印度",       28.61,  77.21),
        "AE": ("阿联酋",     25.20,  55.27),
        "AU": ("澳大利亚",  -33.87, 151.21),
        "NZ": ("新西兰",    -36.85, 174.76),
        "GB": ("英国",       51.51,  -0.13),
        "FR": ("法国",       48.86,   2.35),
        "DE": ("德国",       52.52,  13.40),
        "NL": ("荷兰",       52.37,   4.90),
        "CH": ("瑞士",       47.37,   8.54),
        "ES": ("西班牙",     40.42,  -3.70),
        "IT": ("意大利",     41.90,  12.50),
        "SE": ("瑞典",       59.33,  18.07),
        "NO": ("挪威",       59.91,  10.75),
        "FI": ("芬兰",       60.17,  24.94),
        "DK": ("丹麦",       55.68,  12.57),
        "PL": ("波兰",       52.23,  21.01),
        "RU": ("俄罗斯",     55.76,  37.62),
        "TR": ("土耳其",     41.01,  28.98),
        "US": ("美国",       39.83, -98.58),
        "CA": ("加拿大",     45.42, -75.70),
        "MX": ("墨西哥",     19.43, -99.13),
        "BR": ("巴西",      -23.55, -46.63),
        "AR": ("阿根廷",    -34.60, -58.38),
        "ZA": ("南非",      -26.20,  28.05),
    ]

    /// Infers the solar reference location from system TimeZone & Locale Region.
    /// When the system Region differs from the TimeZone's default country while remaining
    /// within the same solar meridian belt (±35°), honors the user's System Region setting
    /// (e.g. Region=HK/TW/SG under UTC+8). Otherwise uses the specific IANA timezone city.
    static func resolveRegion(timeZone: TimeZone = .current, locale: Locale = .current, date: Date = Date()) -> SolarRegion {
        let tzID = timeZone.identifier
        let regionCode = locale.region?.identifier.uppercased()
        let utcMeridian = Double(timeZone.secondsFromGMT(for: date)) / 3600.0 * 15.0

        if let tzInfo = timezoneTable[tzID] {
            if let rc = regionCode, rc != tzInfo.regionCode, let reg = regionTable[rc],
               abs(reg.lon - utcMeridian) <= 35.0 {
                return SolarRegion(
                    name: reg.name,
                    latitude: reg.lat,
                    longitude: reg.lon,
                    sourceLabel: "\(reg.name)（\(tzID)）"
                )
            }
            return SolarRegion(
                name: tzInfo.name,
                latitude: tzInfo.lat,
                longitude: tzInfo.lon,
                sourceLabel: "\(tzInfo.name)（\(tzID)）"
            )
        }

        if let rc = regionCode, let reg = regionTable[rc],
           abs(reg.lon - utcMeridian) <= 45.0 {
            return SolarRegion(
                name: reg.name,
                latitude: reg.lat,
                longitude: reg.lon,
                sourceLabel: "\(reg.name)（\(tzID)）"
            )
        }

        // Generic global fallback using timezone meridian and mid-latitude.
        let approxLon = max(-180.0, min(180.0, utcMeridian))
        let isSouth = tzID.hasPrefix("Australia/") || tzID.hasPrefix("Pacific/Auckland")
            || tzID.hasPrefix("America/Argentina") || tzID.hasPrefix("America/Santiago")
            || tzID.hasPrefix("America/Sao_Paulo") || tzID.hasPrefix("Africa/Johannesburg")
        let approxLat = isSouth ? -33.0 : 35.0
        return SolarRegion(
            name: tzID,
            latitude: approxLat,
            longitude: approxLon,
            sourceLabel: tzID
        )
    }

    // MARK: - NOAA Solar Equations (Atmospheric Refraction Zenith = 90.833°)

    /// Round events to the minute used by the keyboard and its preview.
    static func solarCycle(for date: Date, region: SolarRegion, timeZone: TimeZone = .current) -> SolarCycle {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let dayOfYear = cal.ordinality(of: .day, in: .year, for: date) ?? 1
        let year = cal.component(.year, from: date)
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let daysInYear = isLeap ? 366.0 : 365.0

        // Fractional year at local noon (radians)
        let gamma = (2.0 * Double.pi / daysInYear) * (Double(dayOfYear - 1))

        // Equation of time (minutes)
        let eqTime = 229.18 * (
            0.000075
            + 0.001868 * cos(gamma)
            - 0.032077 * sin(gamma)
            - 0.014615 * cos(2.0 * gamma)
            - 0.040849 * sin(2.0 * gamma)
        )

        // Solar declination (radians)
        let decl = 0.006918
            - 0.399912 * cos(gamma)
            + 0.070257 * sin(gamma)
            - 0.006758 * cos(2.0 * gamma)
            + 0.000907 * sin(2.0 * gamma)
            - 0.002697 * cos(3.0 * gamma)
            + 0.001480 * sin(3.0 * gamma)

        let latRad = region.latitude * Double.pi / 180.0
        let zenithRad = 90.833 * Double.pi / 180.0

        let cosHA = (cos(zenithRad) / (cos(latRad) * cos(decl))) - (tan(latRad) * tan(decl))
        if cosHA < -1.0 { return .polarDay }
        if cosHA > 1.0 { return .polarNight }

        let haDeg = acos(cosHA) * 180.0 / Double.pi
        let solarNoonUTC = 720.0 - 4.0 * region.longitude - eqTime
        let sunriseUTC = solarNoonUTC - 4.0 * haDeg
        let sunsetUTC = solarNoonUTC + 4.0 * haDeg

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcMidnight = utcCal.date(from: cal.dateComponents([.year, .month, .day], from: date))!
        return .regular(
            sunrise: utcMidnight.addingTimeInterval(sunriseUTC.rounded() * 60),
            sunset: utcMidnight.addingTimeInterval(sunsetUTC.rounded() * 60)
        )
    }

    private static func solarDark(at date: Date, region: SolarRegion, timeZone: TimeZone) -> Bool {
        let cycle = solarCycle(for: date, region: region, timeZone: timeZone)
        switch cycle {
        case .polarDay: return false
        case .polarNight: return true
        case .regular(let rise, let set):
            if rise <= date && date < set { return false }
            // Before sunrise, yesterday's sunset can still be ahead. A sunrise
            // from tomorrow's cycle can likewise fall before midnight tonight.
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            let adjacent = cal.date(byAdding: .day, value: date < rise ? -1 : 1, to: date)!
            guard case .regular(let otherRise, let otherSet) = solarCycle(
                for: adjacent, region: region, timeZone: timeZone
            ) else { return true }
            return date < otherRise || date >= otherSet
        }
    }

    private static func formatEvent(_ event: Date, on date: Date, timeZone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let time = formatMinutes(minuteOfDay(for: event, in: timeZone))
        if cal.isDate(event, inSameDayAs: date) { return time }
        return (event < date ? "前日" : "次日") + time
    }

    // MARK: - Unified Resolution

    /// Returns `nil` to follow system appearance, `false` for light, `true` for dark.
    static func resolveDark(mode: KeyboardAppearanceMode,
                            darkStartMinutes: Int = defaultDarkStartMinutes,
                            darkEndMinutes: Int = defaultDarkEndMinutes,
                            date: Date = Date(),
                            timeZone: TimeZone = .current,
                            locale: Locale = .current) -> Bool? {
        switch mode {
        case .system:
            return nil
        case .light:
            return false
        case .dark:
            return true
        case .custom:
            let nowMin = minuteOfDay(for: date, in: timeZone)
            return isMinute(nowMin, inRangeFrom: darkStartMinutes, to: darkEndMinutes)
        case .solar:
            let region = resolveRegion(timeZone: timeZone, locale: locale, date: date)
            return solarDark(at: date, region: region, timeZone: timeZone)
        }
    }

    /// Computes a short human-readable status summary for the Settings preview card.
    static func statusSummary(mode: KeyboardAppearanceMode,
                              darkStartMinutes: Int,
                              darkEndMinutes: Int,
                              themeDark: Bool? = nil,
                              date: Date = Date(),
                              timeZone: TimeZone = .current,
                              locale: Locale = .current) -> (headline: String, detail: String, badge: String, isDark: Bool?) {
        let dark = resolveDark(
            mode: mode, darkStartMinutes: darkStartMinutes, darkEndMinutes: darkEndMinutes,
            date: date, timeZone: timeZone, locale: locale
        ) ?? themeDark
        let badge: String
        switch dark {
        case nil: badge = "跟随系统"
        case true?: badge = "当前深色"
        case false?: badge = "当前浅色"
        }
        switch mode {
        case .system:
            if let themeDark {
                return ("使用皮肤预设外观", "当前皮肤自带深浅偏好，可在下方手动切换。", badge, themeDark)
            }
            return ("跟随系统外观", "键盘随 macOS 一起切换深浅色。", badge, nil)
        case .light:
            return ("始终使用浅色外观", "键盘始终使用当前皮肤的浅色配色。", badge, false)
        case .dark:
            return ("始终使用深色外观", "键盘始终使用当前皮肤的深色配色。", badge, true)
        case .custom:
            let s = formatMinutes(darkStartMinutes)
            let e = formatMinutes(darkEndMinutes)
            if s == e {
                return ("全天浅色", "两个时间相同，键盘全天使用浅色。", badge, dark)
            }
            return (
                "\(s) 深色 · \(e) 浅色",
                "每天按本地时间自动切换键盘外观。",
                badge, dark
            )
        case .solar:
            let region = resolveRegion(timeZone: timeZone, locale: locale, date: date)
            let cycle = solarCycle(for: date, region: region, timeZone: timeZone)
            switch cycle {
            case .regular(let rise, let set):
                let sunrise = formatEvent(rise, on: date, timeZone: timeZone)
                let sunset = formatEvent(set, on: date, timeZone: timeZone)
                return (
                    "日出 \(sunrise) · 日落 \(sunset)",
                    "按系统地区和时区估算，参考地点为\(region.sourceLabel)。",
                    badge, dark
                )
            case .polarDay:
                return (
                    "今日极昼（全天浅色）",
                    "依据系统地区「\(region.sourceLabel)」计算当前处于极昼期。",
                    badge, dark
                )
            case .polarNight:
                return (
                    "今日极夜（全天深色）",
                    "依据系统地区「\(region.sourceLabel)」计算当前处于极夜期。",
                    badge, dark
                )
            }
        }
    }

    /// Builds a `Date` representing `minutes` (0...1439) in `calendar` anchored on a
    /// non-DST-transition day so time pickers never land in a skipped DST hour.
    static func pickerDate(forMinutes minutes: Int, calendar: Calendar = .current) -> Date {
        let clamped = clampMinutes(minutes)
        let targetHour = clamped / 60
        let targetMinute = clamped % 60
        for (year, month, day) in [(2024, 1, 15), (2024, 7, 15), (2024, 6, 15)] {
            var comps = DateComponents()
            comps.calendar = calendar
            comps.timeZone = calendar.timeZone
            comps.year = year
            comps.month = month
            comps.day = day
            comps.hour = targetHour
            comps.minute = targetMinute
            comps.second = 0
            if let date = calendar.date(from: comps) {
                let resolved = calendar.dateComponents([.hour, .minute], from: date)
                if resolved.hour == targetHour && resolved.minute == targetMinute {
                    return date
                }
            }
        }
        return Date()
    }
}
