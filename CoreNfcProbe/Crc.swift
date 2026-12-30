import Foundation

/// ISO/IEC 14443-A CRC-16 (CRC_A).
///
/// Apple's `NFCMiFareTag.sendMiFareCommand` documentation states explicitly:
/// "For NFCMiFareUltralight commands, you must calculate a 2-byte CRC value
///  and append it to the end of the command data."
/// Android's `NfcA.transceive()` adds and verifies it automatically, so every
/// command byte in the v3.7 Java code is 2 bytes SHORTER than the frame we
/// must send on iOS. This is the #1 porting trap.
enum CrcA {
    /// poly 0x8408 (reflected 0x1021), init 0x6363, LSB-first, output low byte first.
    static func bytes(_ data: [UInt8]) -> [UInt8] {
        var crc: UInt16 = 0x6363
        for b in data {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                if (crc & 1) != 0 { crc = (crc >> 1) ^ 0x8408 }
                else { crc >>= 1 }
            }
        }
        return [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF)]
    }

    /// True when the last 2 bytes are a valid CRC_A of everything before them.
    static func validate(_ frame: [UInt8]) -> Bool {
        guard frame.count >= 3 else { return false }
        let c = bytes(Array(frame[0..<(frame.count - 2)]))
        return c[0] == frame[frame.count - 2] && c[1] == frame[frame.count - 1]
    }
}

enum Hex {
    static func str(_ b: [UInt8], maxBytes: Int = 64) -> String {
        if b.isEmpty { return "(empty)" }
        let n = min(b.count, maxBytes)
        var s = b[0..<n].map { String(format: "%02X", $0) }.joined(separator: " ")
        if b.count > n { s += " ...(+\(b.count - n)B)" }
        return s
    }
    static func str(_ d: Data) -> String { str([UInt8](d)) }
}
