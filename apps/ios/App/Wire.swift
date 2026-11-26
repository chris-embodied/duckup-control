import CryptoKit
import Foundation

enum WireError: LocalizedError {
    case malformed, authentication, disconnected, busy, timeout
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .malformed: "设备响应格式不正确"
        case .authentication: "设备身份或连接密钥校验失败"
        case .disconnected: "蓝牙连接已断开"
        case .busy: "正在等待上一条指令"
        case .timeout: "设备响应超时"
        case .refused(let reason):
            switch reason {
            case "Acquire control first": "请先在遥控页点「开始遥控」。"
            case "Another phone has control", "Control is already in use": "其他设备正在操控，请先在那台设备上退出遥控。"
            case "Wait for HOME confirmation": "鸭子正在调整站姿，请等它站稳。"
            case "Stand or exit sitting mode before HOME": "鸭子正坐着，请先点「站起来」。"
            case "Walking policy is not running": "鸭子还没有进入行走状态。"
            case "Not in neutral remote mode": "先松开摇杆和方向键，再试一次。"
            case "Waiting for live bus, IMU and upright posture": "请扶正鸭子，并在「观察」检查舵机和姿态传感器。"
            default: reason
            }
        }
    }
}

struct LineBuffer {
    private var remainder = Data()
    static let maximum = 32_768

    mutating func append(_ data: Data) throws -> [Data] {
        remainder.append(data)
        var lines: [Data] = []
        while let delimiter = remainder.firstIndex(of: 10) {
            guard remainder.distance(from: remainder.startIndex, to: delimiter) <= Self.maximum else {
                throw WireError.malformed
            }
            lines.append(Data(remainder[..<delimiter]))
            remainder.removeSubrange(...delimiter)
        }
        guard remainder.count <= Self.maximum else { throw WireError.malformed }
        return lines
    }
}

enum Wire {
    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WireError.malformed
        }
        return object
    }

    static func encode(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    static func frame(_ value: [String: Any]) throws -> Data {
        try encode(value) + Data([10])
    }

    static func key(_ text: String) -> SymmetricKey? {
        let credential = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if credential.utf8.count == 6, credential.utf8.allSatisfy({ (48...57).contains($0) }) {
            let digest = SHA256.hash(data: Data(("duck-base/observe-pin/v1:" + credential).utf8))
            return SymmetricKey(data: digest)
        }
        return decodeHex(credential, size: 32)
            .map { SymmetricKey(data: $0) }
    }

    static func ownerCodeBytes(_ code: String, for id: String) throws -> Data {
        let prefix = "duckbase-owner:v1:"
        let hex = code.utf8.dropFirst(prefix.utf8.count)
        guard code.hasPrefix(prefix), hex.count == 64,
              hex.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw WireError.refused("请扫描制卡时生成的遥控钥匙二维码")
        }
        return try ownerKeyBytes(Data(hex), for: id)
    }

    static func ownerKeyBytes(_ file: Data, for id: String) throws -> Data {
        var hex = file
        if hex.last == 10 {
            hex.removeLast()
            if hex.last == 13 { hex.removeLast() }
        }
        guard hex.count == 64, let bytes = decodeHex(String(decoding: hex, as: UTF8.self), size: 32) else {
            throw WireError.refused("请选择配置 DuckUp 时保存的 duck-home.key 文件")
        }
        let fingerprint = SHA256.hash(data: bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
        guard fingerprint == id else { throw WireError.refused("这份遥控钥匙和当前鸭子不匹配") }
        return bytes
    }

    static func isNonce(_ text: String) -> Bool { decodeHex(text, size: 16) != nil }

    private static func decodeHex(_ text: String, size: Int) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count == size * 2 else { return nil }
        var result = Data()
        for offset in stride(from: 0, to: bytes.count, by: 2) {
            let hex = bytes[offset..<offset + 2]
            guard hex.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let value = UInt8(String(decoding: hex, as: UTF8.self), radix: 16) else { return nil }
            result.append(value)
        }
        return result
    }

    private static func signedData(_ direction: String, _ nonce: String, _ seq: Int, _ payload: Data) -> Data {
        Data("\(direction):\(nonce):\(seq):".utf8) + payload
    }

    static func request(_ body: [String: Any], key: SymmetricKey, nonce: String, seq: Int) throws -> Data {
        let payload = try encode(body)
        let code = HMAC<SHA256>.authenticationCode(
            for: signedData("request", nonce, seq, payload), using: key
        )
        let hex = code.map { String(format: "%02x", $0) }.joined()
        return try frame(["seq": seq, "body": payload.base64EncodedString(), "mac": hex])
    }

    static func response(_ envelope: [String: Any], key: SymmetricKey, nonce: String, seq: Int)
        throws -> [String: Any] {
        guard envelope["seq"] as? Int == seq, let body = envelope["body"] as? String,
              let payload = Data(base64Encoded: body), let hex = envelope["mac"] as? String,
              let mac = decodeHex(hex, size: 32),
              HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signedData("response", nonce, seq, payload),
                                                    using: key) else { throw WireError.authentication }
        return try object(payload)
    }
}
