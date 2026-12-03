import SwiftUI
import LockWidgetsCore

/// One item of the info strip, resolved from the live data.
private struct InfoValue: Identifiable {
    let id: InfoStripItem
    let symbol: String
    /// Short value for the centre of a gauge ("22°", "85%", "6:59").
    let short: String
    /// Value for the text line ("22°", "AQI 42", "10:30 Standup").
    let line: String
    let fraction: Double
    let tint: Color
    /// Weather symbols keep their own colours when tinted.
    var multicolor = false
}

/// The info strip on the lock screen: the chosen items in order, either as small round gauges
/// (value ring + symbol + value) or as one compact line of text.
struct InfoStripView: View {
    static let placementKey = "infoStrip"

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var store: WidgetStore
    @Environment(\.uiScale) private var k
    @Environment(\.widgetTheme) private var theme
    @Environment(\.isWidgetPreview) private var isPreview

    var body: some View {
        let cfg = settings.config
        if cfg.infoStripEnabled, cfg.infoStripItems.contains(where: \.enabled) {
            // Clock-bound items (sunrise/sunset, next event) refresh once a minute; everything else
            // follows the store.
            TimelineView(.periodic(from: .now, by: 60)) { ctx in
                let values = cfg.infoStripItems.filter(\.enabled).compactMap { value(for: $0.item, now: ctx.date) }
                Group {
                    if values.isEmpty {
                        EmptyView()
                    } else if cfg.infoStripStyle == .gauges {
                        HStack(spacing: 12 * k) {
                            ForEach(values) { InfoGauge(value: $0, tinted: cfg.infoStripTinted) }
                        }
                    } else {
                        textLine(values, tinted: cfg.infoStripTinted)
                    }
                }
                .animation(.spring(response: 0.4, dampingFraction: 0.82), value: values.map(\.id))
            }
        }
    }

    private func textLine(_ values: [InfoValue], tinted: Bool) -> some View {
        HStack(spacing: 16 * k) {
            ForEach(values) { v in
                HStack(spacing: 5 * k) {
                    InfoSymbol(value: v, tinted: tinted, size: 14 * k)
                    Text(v.line)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: v.id == .nextEvent ? 170 * k : nil, alignment: .leading)
                        .fixedSize(horizontal: v.id != .nextEvent, vertical: false)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .font(rounded(15 * k, .semibold))
        .monospacedDigit()
        .foregroundStyle(theme.glyph)
        .lineLimit(1)
    }

    // MARK: Data

    private func value(for item: InfoStripItem, now: Date) -> InfoValue? {
        let tinted = settings.config.infoStripTinted
        switch item {
        case .weather:
            guard let w = store.weather else { return placeholder(item) }
            let c = w.unit == .celsius ? w.temperature : (w.temperature - 32) * 5 / 9
            let t = "\(Int(w.temperature.rounded()))°"
            return InfoValue(id: item, symbol: w.symbol, short: t, line: t,
                             fraction: temperatureFraction(current: w.temperature, low: w.low, high: w.high),
                             tint: tinted ? temperatureColor(celsius: c) : theme.glyph, multicolor: true)
        case .macBattery:
            guard let b = store.mac else { return placeholder(item) }
            let charging = b.chargeState == .charging
            return InfoValue(id: item, symbol: charging ? "bolt.fill" : BatteryLook.symbol(for: b.level, charging: false),
                             short: "\(b.level)", line: "\(b.level)%", fraction: Double(b.level) / 100,
                             tint: batteryColor(b.level, charging: charging))
        case .accessoryBattery:
            let devices = store.visiblePeripherals(hidden: settings.config.hiddenDevices)
            guard let d = InfoStripLogic.primaryAccessory(devices) else { return placeholder(item) }
            return InfoValue(id: item, symbol: SFSymbol.symbol(for: d), short: "\(d.level)", line: "\(d.level)%",
                             fraction: Double(d.level) / 100, tint: batteryColor(d.level, charging: d.isCharging))
        case .airQuality:
            guard let aqi = store.weather?.airQuality else { return placeholder(item) }
            let level = AirQualityLevel(aqi: aqi)
            return InfoValue(id: item, symbol: "aqi.medium", short: "\(aqi)", line: "AQI \(aqi)",
                             fraction: InfoStripLogic.aqiFraction(aqi),
                             tint: tinted ? Color(red: level.rgb.0, green: level.rgb.1, blue: level.rgb.2) : theme.glyph)
        case .sunriseSunset:
            guard let sun = store.weather?.nextSunEvent(now: now) else { return placeholder(item) }
            let time = TimeFormat.time(sun.date, h24: settings.config.use24Hour)
            return InfoValue(id: item, symbol: sun.symbol, short: time, line: time, fraction: sun.progress,
                             tint: tinted ? (sun.isSunrise ? .yellow : .orange) : theme.glyph, multicolor: true)
        case .nextEvent:
            guard let e = store.nextEvent, e.end > now else { return placeholder(item) }
            let happening = e.start <= now
            let time = happening ? "Now" : TimeFormat.time(e.start, h24: settings.config.use24Hour)
            return InfoValue(id: item, symbol: "calendar", short: time, line: "\(time) \(e.title)",
                             fraction: InfoStripLogic.eventFraction(start: e.start, end: e.end, now: now),
                             tint: tinted ? (e.colorHex.flatMap(Color.init(hex:)) ?? theme.accent) : theme.glyph)
        }
    }

    /// Missing data hides the item on the lock screen; previews show a dash so it can be placed.
    private func placeholder(_ item: InfoStripItem) -> InfoValue? {
        guard isPreview else { return nil }
        return InfoValue(id: item, symbol: item.symbol, short: "—", line: "—", fraction: 0, tint: theme.glyph)
    }

    private func batteryColor(_ level: Int, charging: Bool) -> Color {
        guard settings.config.infoStripTinted else { return theme.glyph }
        if charging { return .green }
        if level < settings.config.lowBatteryThreshold { return .red }
        if level < 50 { return .orange }
        return .green
    }
}

/// Symbol in the strip: value-coloured when tinted (weather keeps its multicolour), otherwise the
/// glyph colour.
private struct InfoSymbol: View {
    let value: InfoValue
    let tinted: Bool
    let size: CGFloat
    @Environment(\.widgetTheme) private var theme

    var body: some View {
        let image = Image(systemName: value.symbol).font(.system(size: size, weight: .semibold))
        Group {
            if tinted && value.multicolor && value.id == .weather {
                image.symbolRenderingMode(.multicolor).foregroundStyle(theme.glyph)
            } else if tinted {
                image.symbolRenderingMode(.hierarchical).foregroundStyle(value.tint)
            } else {
                image.symbolRenderingMode(.hierarchical).foregroundStyle(theme.glyph)
            }
        }
        .contentTransition(.symbolEffect(.replace))
    }
}

/// iOS-style circular gauge: an arc open at the bottom filled to the value, the value in the
/// middle and the symbol in the gap.
private struct InfoGauge: View {
    let value: InfoValue
    let tinted: Bool
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.uiScale) private var k
    @Environment(\.widgetTheme) private var theme

    var body: some View {
        let diameter = 50 * k
        let line = 4.5 * k
        let sweep = 0.75 // 270°
        let gauge = ZStack {
            Circle()
                .trim(from: 0, to: sweep)
                .stroke(theme.track, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle()
                .trim(from: 0, to: sweep * max(0, min(1, value.fraction)))
                .stroke(tinted ? value.tint : theme.glyph.opacity(0.9), style: StrokeStyle(lineWidth: line, lineCap: .round))
                .opacity(value.fraction > 0 ? 1 : 0)
                .rotationEffect(.degrees(135))
                .animation(.spring(response: 0.6, dampingFraction: 0.85), value: value.fraction)
            Text(value.short)
                .font(rounded((value.short.count > 3 ? 12 : 15) * k, .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .foregroundStyle(theme.glyph)
                .frame(width: diameter - line * 4)
                .offset(y: -2 * k)
            InfoSymbol(value: value, tinted: tinted, size: 10 * k)
                .offset(y: diameter * 0.36)
        }
        .frame(width: diameter, height: diameter)

        Group {
            if theme.glass {
                gauge.padding(5 * k).background(GlassBackground(shape: Circle()))
            } else {
                gauge
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }
}

/// The info strip on its own (free arrangement), with the row's size and theme.
struct SingleInfoStripView: View {
    var screenKey: String? = nil
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var store: WidgetStore

    var body: some View {
        let k = settings.lockScale
        let theme = WidgetTheme.resolve(settings: settings, store: store, screenKey: screenKey)
        InfoStripView()
            .padding(10 * k)
            .shadow(color: theme.floating && !theme.glass ? theme.shadow : .clear, radius: 8 * k, y: 3 * k)
            .environment(\.uiScale, k)
            .environment(\.widgetTheme, theme)
    }
}
