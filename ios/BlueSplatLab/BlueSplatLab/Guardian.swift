// Blue Splat — equipment guardian. Training never pushes the phone into "serious" heat for long,
// never trains hot while charging, never drains the battery below 20 %.
// Brush calls back on its training thread after every step; `gate` blocks that thread, which pauses
// the GPU work (the stream is pulled one step at a time). Measured 2026-12-11 on iPhone 17 Pro Max:
// 2000 steps at 1920 px reached "serious" after 62 s and stayed there 75 % of the run.
import Foundation

final class Guardian {
    static let shared = Guardian()

    // written by the main thread (UIDevice is main-only), read by the training thread
    var batteryLevel: Float = -1       // 0…1, -1 unknown
    var charging = false
    var onNote: ((String) -> Void)?

    private(set) var pausedSeconds = 0.0
    private(set) var slowedSteps = 0
    private(set) var pauses = 0
    private var cooling = false         // latched until the phone is back to nominal (hysteresis)
    private var lastReturn = Date()
    private var lastNote = ""

    func reset() { pausedSeconds = 0; slowedSteps = 0; pauses = 0; cooling = false; lastReturn = Date(); lastNote = "" }

    private func note(_ s: String) { if s != lastNote { lastNote = s; onNote?(s) } }

    /// Why training must wait now, or nil.
    private func pauseReason(_ t: ProcessInfo.ThermalState) -> String? {
        if t == .serious || t == .critical { cooling = true }
        if cooling {
            if t == .nominal { cooling = false } else { return "Paused: cooling down" }
        }
        if !charging, batteryLevel >= 0, batteryLevel < 0.20 { return "Paused: battery below 20 %" }
        return nil
    }

    /// Call after every training step on the training thread.
    func gate() {
        let step = Date().timeIntervalSince(lastReturn)
        var paused = false
        while let why = pauseReason(ProcessInfo.processInfo.thermalState) {
            if !paused { paused = true; pauses += 1; note(why) }
            Thread.sleep(forTimeInterval: 2)
            pausedSeconds += 2
        }
        let t = ProcessInfo.processInfo.thermalState
        // duty cycle: warm, charging or Low Power Mode -> GPU rests between steps
        var rest = 0.0
        if t == .fair { rest = charging ? 1.0 : 0.6 }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { rest = max(rest, 0.6) }
        if rest > 0 {
            slowedSteps += 1
            note(rest >= 1 ? "Gentle: warm while charging" : "Gentle: phone is warm")
            Thread.sleep(forTimeInterval: min(1, step * rest))
        } else {
            note("Full speed")
        }
        lastReturn = Date()
    }

    var summary: [String: Any] { ["pausedSeconds": pausedSeconds, "slowedSteps": slowedSteps, "pauses": pauses] }
}
