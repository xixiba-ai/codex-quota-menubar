import AppKit

extension ResetReminderTier {
    var color: NSColor? {
        switch self {
        case .red, .awaitingConfirmation: return .systemRed
        case .orange: return .systemOrange
        case .unknown: return nil
        case .normal, .disabled: return nil
        }
    }

    var statusText: String {
        switch self {
        case .disabled: return L10n.tr("提醒已关闭")
        case .unknown: return L10n.tr("长期重置时间未知")
        case .awaitingConfirmation: return L10n.tr("等待新周期确认")
        case .red: return L10n.tr("即将重置")
        case .orange: return L10n.tr("临近重置")
        case .normal: return L10n.tr("距重置时间充足")
        }
    }
}

/// Native disabled menu items may dim attributed foreground colors. A noninteractive
/// label view preserves semantic red/orange while keeping information rows inactive.
@MainActor
final class ResetReminderMenuRow: NSView {
    init(title: String, color: NSColor) {
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.textColor = color
        label.sizeToFit()
        let width = max(280, label.frame.width + 42)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        label.frame = NSRect(x: 20, y: 3, width: width - 38, height: 18)
        label.autoresizingMask = [.width]
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension ReminderRGB {
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    init?(nsColor: NSColor) {
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        self.init(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent))
        guard isValid else { return nil }
    }
}

extension CreditExpirationReminderStatus {
    var statusText: String {
        switch self {
        case .disabled: return L10n.tr("重置卡到期提醒已关闭")
        case .unavailable: return L10n.tr("当前没有可用重置卡")
        case .unknown: return L10n.tr("未提供可用重置卡的未来到期明细")
        case .normal(let deadline): return L10n.tr("已知可用重置卡到期：\(Self.date(deadline))")
        case .expiring(let deadline): return L10n.tr("重置卡即将到期：\(Self.date(deadline))")
        }
    }
    private static func date(_ value: Date) -> String {
        value.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
    }
}

extension QuotaReminderEvaluation {
    var statusBarColor: NSColor? {
        switch source {
        case .credit: return creditColor.nsColor
        case .week: return weekTier.color
        case nil: return nil
        }
    }
    var sourceText: String {
        switch source {
        case .credit: return L10n.tr("状态栏颜色来源：重置卡到期") + " · " + creditStatus.statusText
        case .week:
            var text = L10n.tr("状态栏颜色来源：长期／周额度重置") + " · " + weekTier.statusText
            if let weekDeadline {
                let date = weekDeadline.formatted(.dateTime.year().month().day().hour().minute().locale(L10n.locale))
                text += " · " + L10n.tr("周额度重置时间：\(date)")
            }
            return text
        case nil: return L10n.tr("状态栏颜色：正常（没有触发提醒）")
        }
    }
}
