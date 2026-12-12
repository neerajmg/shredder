import CommonCrypto
import Darwin
import Security

public enum SecureRandom {
    /// Cryptographically secure random bytes from the system generator.
    public static func bytes(_ count: Int) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &buffer)
        precondition(status == errSecSuccess, "system random generator failed")
        return buffer
    }

    private static let nameAlphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8)

    /// A random file name of `length` characters, safe on every file system.
    public static func name(length: Int) -> String {
        let count = max(1, min(length, 255))
        var result = [UInt8]()
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(nameAlphabet[Int(arc4random_uniform(UInt32(nameAlphabet.count)))])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

/// AES-256 in counter mode used as a fast, reproducible stream of random
/// bytes. Overwrite passes write this stream; the read-back check rebuilds
/// it from the same key to compare, so nothing needs to be stored.
public final class Keystream {
    private var cryptor: CCCryptorRef?

    public let key: [UInt8]
    public let iv: [UInt8]

    /// A stream with a fresh random key. The counter block is a random 64-bit
    /// nonce followed by a 64-bit counter starting at zero: CommonCrypto
    /// increments only the low 64 bits, and starting at zero means they can't
    /// wrap within any real drive, so `seeked(to:)` lands exactly.
    public convenience init() {
        self.init(key: SecureRandom.bytes(kCCKeySizeAES256),
                  iv: SecureRandom.bytes(8) + [UInt8](repeating: 0, count: 8))
    }

    public init(key: [UInt8], iv: [UInt8]) {
        precondition(key.count == kCCKeySizeAES256 && iv.count == kCCBlockSizeAES128)
        self.key = key
        self.iv = iv
        var ref: CCCryptorRef?
        let status = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0,
            CCModeOptions(kCCModeOptionCTR_BE), &ref)
        precondition(status == kCCSuccess, "AES-CTR setup failed")
        cryptor = ref
    }

    /// A second stream that produces the same bytes from the start.
    public func restarted() -> Keystream {
        Keystream(key: key, iv: iv)
    }

    /// A stream producing the same bytes as this one would from byte
    /// `offset` on (`offset` must be a multiple of 16). Counter mode lets
    /// a check jump straight to any sample of a whole-drive pass. Only the
    /// low 64 bits of the counter block change, as in CommonCrypto.
    public func seeked(to offset: Int64) -> Keystream {
        precondition(offset >= 0 && offset % Int64(kCCBlockSizeAES128) == 0)
        var low: UInt64 = 0
        for byte in iv[8..<16] { low = low << 8 | UInt64(byte) }
        let (sum, overflow) = low.addingReportingOverflow(UInt64(offset / Int64(kCCBlockSizeAES128)))
        precondition(!overflow, "counter would wrap")
        var counter = Array(iv[0..<8])
        for shift in stride(from: 56, through: 0, by: -8) { counter.append(UInt8(truncatingIfNeeded: sum >> UInt64(shift))) }
        return Keystream(key: key, iv: counter)
    }

    /// Fills `count` bytes at `buffer` with the next bytes of the stream.
    public func fill(_ buffer: UnsafeMutableRawPointer, _ count: Int) {
        memset(buffer, 0, count)
        var moved = 0
        // Encrypting zeros in counter mode yields the raw keystream.
        let status = CCCryptorUpdate(cryptor, buffer, count, buffer, count, &moved)
        precondition(status == kCCSuccess && moved == count, "AES-CTR stream failed")
    }

    deinit {
        if let cryptor { CCCryptorRelease(cryptor) }
    }
}
