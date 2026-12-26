import CommonCrypto
import Foundation

// MARK: - AES-128-ECB + PKCS7（小飞机网盘的信封算法）
//
// Python 版是纯 Python 实现的 _AESEngine / _aes_ecb_encrypt_hex；
// iOS 上直接用系统 CommonCrypto 的 CCCrypt，算法完全一致：
//   encryptHex(s) = AES-128-ECB + PKCS7 加密后转大写 HEX
//   key = "dingHao-disk-app"（16 字节）

enum AESUtil {
    /// AES-ECB 加密（PKCS7 填充），失败返回 nil
    static func ecbEncrypt(key: Data, data: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLength = 0
        // 先把容量取到局部变量：withUnsafeMutableBytes 期间 out 已被独占访问，
        // 闭包里再读 out.count 会触发“overlapping accesses”编译错误。
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                            keyPtr.baseAddress, key.count,
                            nil,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }

    /// AES-128-ECB + PKCS7 → 大写 HEX（与 Python _aes_ecb_encrypt_hex 等价）
    static func ecbEncryptHex(key: Data, text: String) -> String? {
        guard let plain = text.data(using: .utf8) else { return nil }
        guard let cipher = ecbEncrypt(key: key, data: plain) else { return nil }
        return cipher.map { String(format: "%02x", $0) }.joined().uppercased()
    }
}
