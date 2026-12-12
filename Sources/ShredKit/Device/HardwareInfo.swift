import Darwin
import Foundation

/// Which security chip protects the Mac's internal storage. On Apple silicon
/// and T2 Macs, internal storage is encrypted in hardware with keys that
/// never leave the chip, and forensic tools can only copy files the system
/// still lists: they can't carve deleted data out of free space.
public struct HardwareInfo: Codable, Sendable, Equatable {
    public enum Chip: String, Codable, Sendable {
        case appleSilicon
        case intelT2
        case intel
    }

    public var chip: Chip

    public init(chip: Chip) {
        self.chip = chip
    }

    /// Internal storage is hardware-encrypted with keys bound to the chip.
    public var hasHardwareStorageEncryption: Bool {
        chip == .appleSilicon || chip == .intelT2
    }

    public static func current() -> HardwareInfo {
        if sysctlInt("hw.optional.arm64") == 1 {
            return HardwareInfo(chip: .appleSilicon)
        }
        return HardwareInfo(chip: hasT2() ? .intelT2 : .intel)
    }

    private static func sysctlInt(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    private static func hasT2() -> Bool {
        guard let result = try? Command.run("/usr/sbin/system_profiler", ["SPiBridgeDataType"]) else {
            return false
        }
        return result.output.contains("T2")
    }
}
