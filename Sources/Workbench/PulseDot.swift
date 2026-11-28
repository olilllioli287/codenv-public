import AppKit
import SwiftUI

/// 「工作中」綠點的柔和呼吸閃爍：一個全域時鐘給所有點共用（不是每個點一個 Timer）；
/// 沒有任何工作中的點、codenv 在背景、或開了「減少動態效果」時時鐘不跑，點維持實心
final class PulseClock: ObservableObject {
    static let shared = PulseClock()
    @Published private(set) var alpha: Double = 1
    /// 0..<1 單調循環相位（與 alpha 共用同一個 15Hz 時鐘；供光環擴散動畫使用）
    @Published private(set) var phase: Double = 0
    private(set) var users = 0
    private var timer: Timer?
    private var active = NSApp?.isActive ?? true
    private var observers: [NSObjectProtocol] = []
    @Published private(set) var isRunning = false
    static let period = 1.4
    /// 測試掛鉤（僅 --state-dir 隔離實例可啟用）：背景測試略過 NSApp.isActive 檢查，讓光環／脈動時鐘正常推進
    static var forceAnimateForTest = false {
        didSet { shared.update() }
    }

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.active = true; self?.update() })
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.active = false; self?.update() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.update() })
    }

    func retain() { users += 1; update() }
    func release() { users = max(0, users - 1); update() }

    private func update() {
        let go = users > 0 && (active || Self.forceAnimateForTest) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if go, timer == nil {
            let t = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
            isRunning = true
            tick()
        } else if !go, let t = timer {
            t.invalidate(); timer = nil
            isRunning = false
            alpha = 1
            phase = 0
        } else if isRunning != (timer != nil) {
            isRunning = timer != nil
        }
    }

    private func tick() {
        let p = ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: Self.period) / Self.period
        phase = p
        alpha = 0.675 + 0.325 * cos(p * 2 * .pi)      // 1 → 0.35 → 1
    }
}

/// 工作中才用這個（其他狀態用一般實心圓點）：出現時登記、消失時放掉
struct PulseDot: View {
    let color: Color
    let size: CGFloat
    @ObservedObject private var clock = PulseClock.shared
    var body: some View {
        Circle().fill(color).frame(width: size, height: size).opacity(clock.alpha)
            .onAppear { clock.retain() }
            .onDisappear { clock.release() }
    }
}

/// 背景 shell 執行中的脈動光環：沿用 PulseClock 單一時鐘，固定外框尺寸不撐高行高。
/// 執行期間外圈依 phase（0→1）向外擴散淡出、底暈與核心圓點依 alpha 柔和呼吸；結束或離開畫面時自動放掉時鐘。
struct PulseHalo: View {
    let color: Color
    let size: CGFloat
    @ObservedObject private var clock = PulseClock.shared

    var body: some View {
        let coreSize = size * 0.42
        let wave = clock.isRunning ? clock.phase : 0
        let breath = max(0, min(1, (clock.alpha - 0.35) / 0.65))
        let glowDiameter = size * (clock.isRunning ? (0.64 + 0.36 * breath) : 0.78)
        let glowOpacity = clock.isRunning ? (0.16 + 0.28 * breath) : 0.22
        let ringDiameter = size * (clock.isRunning ? (0.44 + 0.56 * wave) : 0.84)
        let ringOpacity = clock.isRunning ? (1.0 - wave) * 0.88 : 0.32
        ZStack {
            Circle()
                .fill(color.opacity(glowOpacity))
                .frame(width: glowDiameter, height: glowDiameter)
            Circle()
                .stroke(color.opacity(ringOpacity), lineWidth: max(1.2, size * 0.12))
                .frame(width: ringDiameter, height: ringDiameter)
            Circle()
                .fill(color)
                .frame(width: coreSize, height: coreSize)
                .opacity(clock.alpha)
        }
        .frame(width: size, height: size)
        .onAppear { clock.retain() }
        .onDisappear { clock.release() }
    }
}
