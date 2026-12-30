import Foundation

/// NTAG I2C plus 1k command set, byte-for-byte identical to the v3.7 Android
/// app's `NtagI2C.java` (which was validated against the real NT3H2111W0FHKH).
/// Only the CRC_A suffix differs: see Crc.swift.
enum Ntag {
    static let GET_VERSION:   UInt8 = 0x60
    static let READ:          UInt8 = 0x30
    static let FAST_READ:     UInt8 = 0x3A
    static let SECTOR_SELECT: UInt8 = 0xC2
    static let FAST_WRITE:    UInt8 = 0xA6

    static let SRAM_PAGE:    UInt8 = 0xF0   // 64 B SRAM mirrored to RF pages F0h..FFh
    static let TERMINATOR:   UInt8 = 0xFF
    static let SESSION_PAGE: UInt8 = 0xEC   // plus: sector 0, page ECh (1k would be F8h/sector3)
    static let SRAM_SIZE = 64

    /// Session register page ECh: [0]=NC_REG ... [6]=NS_REG
    static let NC_PTHRU_ON:  UInt8 = 0x40
    static let NC_PTHRU_DIR: UInt8 = 0x01
    static let NS_RF_LOCKED: UInt8 = 0x20
    static let NS_I2C_LOCKED:UInt8 = 0x40

    /// Append CRC_A -> the exact byte frame handed to sendMiFareCommand.
    static func frame(_ payload: [UInt8]) -> [UInt8] { payload + CrcA.bytes(payload) }

    static func getVersion()  -> [UInt8] { frame([GET_VERSION]) }
    static func read16(_ p: UInt8) -> [UInt8] { frame([READ, p]) }
    static func fastRead(_ a: UInt8, _ b: UInt8) -> [UInt8] { frame([FAST_READ, a, b]) }
    static func selPass1() -> [UInt8] { frame([SECTOR_SELECT, 0xFF]) }
    static func selPass2(_ sector: UInt8) -> [UInt8] { frame([sector, 0, 0, 0]) }

    /// A6 F0 FF + 64 data bytes = 67 B payload (+2 CRC = 69 B on the wire).
    /// NTAG answers with a 4-bit ACK, i.e. NO normal byte frame.
    static func fastWrite(_ block: [UInt8]) -> [UInt8] {
        precondition(block.count == SRAM_SIZE)
        var p: [UInt8] = [FAST_WRITE, SRAM_PAGE, TERMINATOR]
        p += block
        return frame(p)
    }

    /// GET_VERSION: 00 04 04 05 02 02 13 03 = plus 1k (NT3H2111),
    ///              ... 02 02 15 03        = plus 2k,
    ///              00 04 04 05 01 01 13 03 = standard 1k (NT3H1101).
    static func describeVersion(_ body: [UInt8]) -> String {
        guard body.count >= 8 else { return "响应不足 8B: \(Hex.str(body))" }
        let v = Array(body[0..<8])
        let h = Hex.str(v)
        if v == [0x00,0x04,0x04,0x05,0x02,0x02,0x13,0x03] { return "NTAG I2C PLUS 1k (NT3H2111) [\(h)]" }
        if v == [0x00,0x04,0x04,0x05,0x02,0x02,0x15,0x03] { return "NTAG I2C PLUS 2k (NT3H2211) [\(h)]" }
        if v == [0x00,0x04,0x04,0x05,0x01,0x01,0x13,0x03] { return "NTAG I2C 1k (无 FAST_WRITE) [\(h)]" }
        return "未知型号 [\(h)]"
    }

    struct SessionRegs {
        let nc: Int
        let ns: Int
        var pthruOn:   Bool { (nc & Int(NC_PTHRU_ON))  != 0 }
        var pthruDir:  Bool { (nc & Int(NC_PTHRU_DIR)) != 0 }
        var rfLocked:  Bool { (ns & Int(NS_RF_LOCKED)) != 0 }
        var i2cLocked: Bool { (ns & Int(NS_I2C_LOCKED)) != 0 }
        /// v3.7 `checkPtWritePossible()` / `gatePtReady()` condition.
        var ptWritePossible: Bool { pthruOn && pthruDir && rfLocked }
        var desc: String {
            String(format: "NC=0x%02X NS=0x%02X", nc, ns)
                + " PTHRU_ON=\(pthruOn ? 1:0) DIR=\(pthruDir ? 1:0)"
                + " RF_LOCKED=\(rfLocked ? 1:0) I2C_LOCKED=\(i2cLocked ? 1:0)"
        }
    }

    static func parseSession(_ body: [UInt8]) -> SessionRegs? {
        guard body.count >= 7 else { return nil }
        return SessionRegs(nc: Int(body[0]), ns: Int(body[6]))
    }
}
