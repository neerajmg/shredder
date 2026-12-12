import Darwin
import Foundation

/// Properties of one file that change how it can be shredded.
public struct FileFacts: Sendable, Equatable {
    public let stat: FileStat
    /// APFS reports the file may share blocks with a clone (or snapshot).
    public let mayShareBlocks: Bool

    /// Other names point to the same data: overwriting destroys it under all of them.
    public var isHardlinked: Bool { stat.isRegular && stat.nlink > 1 }
    /// An iCloud (or other cloud) placeholder whose data isn't on this Mac.
    public var isDataless: Bool { stat.flags & UInt32(SF_DATALESS) != 0 }
    /// Stored compressed by macOS: writing decompresses it into new blocks,
    /// so the original compressed blocks are not overwritten.
    public var isCompressed: Bool { stat.flags & UInt32(UF_COMPRESSED) != 0 }
    /// Allocated space is well below the logical size.
    public var isSparse: Bool {
        stat.isRegular && stat.blocks * 512 + Int64(stat.blockSize) < stat.size
    }

    public static func gather(_ path: String) throws -> FileFacts {
        let st = try POSIX.lstat(path)
        let shares = st.isRegular ? extendedFlags(path) & UInt64(EF_MAY_SHARE_BLOCKS) != 0 : false
        return FileFacts(stat: st, mayShareBlocks: shares)
    }

    /// ATTR_CMNEXT_EXT_FLAGS via getattrlist. Returns 0 where unsupported.
    static func extendedFlags(_ path: String) -> UInt64 {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        // With FSOPT_ATTR_CMN_EXTENDED, `forkattr` carries the extended common attributes.
        request.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
        var buffer = [UInt8](repeating: 0, count: 64)
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        let rc = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, raw.count, options)
        }
        guard rc == 0 else { return 0 }
        // Layout: UInt32 total length, then the UInt64 flags (4-byte aligned).
        return buffer.withUnsafeBytes { raw in
            let length = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            guard length >= 12 else { return 0 }
            return raw.loadUnaligned(fromByteOffset: 4, as: UInt64.self)
        }
    }
}
