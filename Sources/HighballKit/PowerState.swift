import Foundation
import IOKit.ps

/// How the Mac was powered when a launch began, for the launch header.
///
/// Nothing in Highball changes with the power source, but macOS can: Low Power Mode trades speed
/// for battery life, and it can be set to turn on only on battery. A report of a game that
/// "sometimes lags when unplugged" could not be checked against its own log, which never said
/// whether the Mac was on battery or in Low Power Mode (highball#978). The header records both
/// at launch, nothing more. A change during the session is not seen.
public struct PowerState: Equatable, Sendable {
    public enum Source: String, Sendable {
        case ac = "AC"
        case battery
        case ups = "UPS"
    }

    /// Nil when IOKit gives no answer.
    public var source: Source?
    public var lowPowerMode: Bool

    public init(source: Source?, lowPowerMode: Bool) {
        self.source = source
        self.lowPowerMode = lowPowerMode
    }

    /// This Mac's state now. A Mac with no battery reports AC.
    public static func current() -> PowerState {
        PowerState(source: providingSource(), lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    static func providingSource() -> Source? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return nil }
        return source(providingType: type as String)
    }

    /// The source for the type IOPSGetProvidingPowerSourceType names. Pure.
    static func source(providingType type: String) -> Source? {
        switch type {
        case kIOPMACPowerKey: return .ac
        case kIOPMBatteryPowerKey: return .battery
        case kIOPMUPSPowerKey: return .ups
        default: return nil
        }
    }

    /// The header line. Pure, so each case is tested without unplugging anything.
    public var headerLine: String {
        var line = "# power \(source?.rawValue ?? "unknown")"
        if lowPowerMode { line += ", Low Power Mode on" }
        return line + "\n"
    }
}
