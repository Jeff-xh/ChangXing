import SwiftUI
import AppKit

/// The app's control surface. All power and authorization work belongs to AwakeModel.
@MainActor
struct AwakeView: View {
    @ObservedObject var model: AwakeModel

    private let accent = Color.orange

    var body: some View {
        VStack(spacing: 0) {
            header

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sessionCard

                    if let message = model.errorMessage, !message.isEmpty {
                        errorCard(message)
                    }

                    behaviorCard
                    startupCard

                    if model.systemSleepDisabled || model.recoveryNeeded {
                        restoreRow
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 18)
            }
            .scrollIndicators(.automatic)

            footer
        }
        .frame(width: 400, height: 690)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 45, height: 45)
                .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))

            VStack(alignment: .leading, spacing: 3) {
                Text("常醒")
                    .font(.system(size: 21, weight: .semibold))
                Text("让Mac按你的节奏休息")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                Circle()
                    .fill(model.busy ? Color.orange : (model.active ? Color.green : Color.secondary.opacity(0.5)))
                    .frame(width: 6, height: 6)
                Text(model.busy ? "处理中" : (model.active ? "已开启" : "待机"))
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.045), in: Capsule())
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 17)
    }

    private var sessionCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.statusTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(model.statusDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.active, !model.remaining.isEmpty {
                HStack {
                    Label(model.remaining, systemImage: "clock")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(accent)
                        .accessibilityLabel("剩余时间，\(model.remaining)")
                    Spacer()
                    if model.autoBlackout {
                        Group {
                            if model.blackoutCountdown > 0 {
                                Text("\(model.blackoutCountdown)秒后黑屏")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Button("取消", action: model.cancelManualBlackout)
                                    .accessibilityLabel("取消黑屏倒计时")
                            } else {
                                Button("立即黑屏", action: model.requestManualBlackout)
                                    .disabled(model.busy)
                                    .help("5秒后所有屏幕显示纯黑。移动鼠标或按键恢复。")
                            }
                        }
                        .font(.system(size: 12, weight: .medium))
                        .buttonStyle(.link)
                    }
                }
            }

            Button(action: model.toggleSession) {
                HStack(spacing: 7) {
                    if model.busy {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.8)
                        Text("正在应用设置…")
                    } else {
                        Image(systemName: model.active ? "stop.fill" : "sun.max.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(model.active ? "停止保持唤醒" : "开始保持唤醒")
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 29)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy)
            .keyboardShortcut(.return, modifiers: [])

            HStack(spacing: 8) {
                Text("持续时间")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("持续时间", selection: Binding(
                    get: { model.durationMinutes },
                    set: { model.durationMinutes = $0; model.optionsChanged() }
                )) {
                    Text("不限时").tag(0)
                    Text("30分钟").tag(30)
                    Text("1小时").tag(60)
                    Text("2小时").tag(120)
                    Text("4小时").tag(240)
                    Text("8小时").tag(480)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(model.active || model.busy)
            }
        }
        .padding(15)
        .background(accent.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(accent.opacity(0.13), lineWidth: 1)
        }
    }

    private var behaviorCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("保持唤醒时")

            settingRow(
                title: "闲置20分钟后黑屏",
                detail: model.autoBlackout
                    ? "保持显示器唤醒，避免闲置锁屏。\n移动鼠标或按键即可恢复画面。"
                    : "所有屏幕显示纯黑，后台任务照常运行。",
                icon: "moon.fill",
                isOn: Binding(get: { model.autoBlackout }, set: { model.setAutoBlackout($0) })
            )
            .help("关闭自动黑屏后，可单独设置保持屏幕亮起和避免闲置锁屏。")

            if !model.autoBlackout {
                rowDivider

                settingRow(
                    title: "保持屏幕亮起",
                    detail: "关闭后允许熄屏，任务仍继续运行。",
                    icon: "display",
                    isOn: Binding(
                        get: { model.keepDisplayOn },
                        set: { model.keepDisplayOn = $0; model.optionsChanged() }
                    )
                )

                rowDivider

                settingRow(
                    title: "避免闲置锁屏",
                    detail: "同时保持亮屏，不更改密码或解除手动锁定。",
                    icon: "lock.open",
                    isOn: Binding(
                        get: { model.preventIdleLock },
                        set: { model.preventIdleLock = $0; model.optionsChanged() }
                    )
                )
            }

            rowDivider

            settingRow(
                title: "合盖继续运行",
                detail: model.lidStatusText.isEmpty ? "启用时需要系统管理员授权。" : model.lidStatusText,
                icon: "laptopcomputer",
                isOn: Binding(get: { model.lidEnabled }, set: { model.setLid($0) })
            )

            Text("合盖运行不代表免解锁；再次开盖可能仍需密码。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 27)
                .padding(.top, 1)
                .padding(.bottom, 11)

            rowDivider

            settingRow(
                title: "允许使用电池",
                detail: "默认仅插电生效；使用电池时20%或以下停止。",
                icon: "battery.75percent",
                isOn: Binding(
                    get: { model.allowBattery },
                    set: { model.allowBattery = $0; model.optionsChanged() }
                )
            )

            if !model.powerDescription.isEmpty {
                Text(model.powerDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 27)
                    .padding(.bottom, 2)
            }
        }
        .disabled(model.busy)
    }

    private var startupCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("自动启动")
            settingRow(
                title: "登录时打开常醒",
                detail: nil,
                icon: "person.crop.circle",
                isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) })
            )
            rowDivider
            settingRow(
                title: "打开常醒后自动保持唤醒",
                detail: nil,
                icon: "play.circle",
                isOn: Binding(get: { model.startOnLaunch }, set: { model.setStartOnLaunch($0) })
            )
        }
        .disabled(model.busy)
    }

    private var restoreRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(model.systemSleepDisabled ? "系统当前已禁止休眠" : "合盖模式已停止，请检查休眠设置")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button("恢复正常休眠", action: model.restoreSleep)
                    .font(.system(size: 12))
                    .buttonStyle(.link)
                    .disabled(model.busy)
            }
            Spacer(minLength: 0)
        }
    }

    private func errorCard(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color.orange)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Button("锁屏设置", action: model.openLockSettings)
                    .buttonStyle(.link)
                Spacer()
                Button("退出常醒", action: model.stopAndQuit)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(model.busy)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.bottom, 3)
    }

    private var rowDivider: some View {
        Divider()
            .padding(.leading, 27)
    }

    private func settingRow(title: String, detail: String?, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 17, height: 21)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 5)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(title)
                .accessibilityHint(detail ?? "")
        }
        .padding(.vertical, 10)
    }
}
