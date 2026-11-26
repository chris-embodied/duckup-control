import Foundation

@main
struct OwnerKeyTests {
    static func main() throws {
        // Public test vector, the bytes 0x00 ... 0x1f. SHA-256 is also checked by the board.
        let bytes = Data((0..<32).map(UInt8.init))
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let id = "630dcd2966c43366"
        for file in [hex, hex + "\n", hex.uppercased() + "\r\n"] {
            let decoded = try Wire.ownerKeyBytes(Data(file.utf8), for: id)
            precondition(decoded == bytes)
        }
        let invalid = [("000000", id), (hex + "\n\n", id), (String(hex.dropLast()), id),
                       (" " + String(hex.dropFirst()), id), ("Ｇ" + String(hex.dropFirst()), id),
                       (hex + "00", id), (hex, "0000000000000000")]
        for (file, deviceID) in invalid {
            do {
                _ = try Wire.ownerKeyBytes(Data(file.utf8), for: deviceID)
                fatalError("Invalid owner key accepted")
            } catch WireError.refused { }
        }
        let prefix = "duckbase-owner:v1:"
        let scanned = try Wire.ownerCodeBytes(prefix + hex, for: id)
        precondition(scanned == bytes)
        for (code, deviceID) in [(prefix + hex, "0000000000000000"), (prefix + hex.uppercased(), id),
                                 (prefix + hex + "\n", id), ("duckbase-owner:v2:" + hex, id),
                                 (hex, id), ("https://example.test/" + prefix + hex, id),
                                 (prefix + "000000", id), (prefix + String(hex.dropLast()) + "ａ", id)] {
            do {
                _ = try Wire.ownerCodeBytes(code, for: deviceID)
                fatalError("Invalid owner QR accepted")
            } catch WireError.refused { }
        }
        precondition(Wire.key("000000") != nil)
        print("Owner key checks passed")
    }
}
