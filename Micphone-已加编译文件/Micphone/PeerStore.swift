import Foundation
import Security
import UIKit

/// 设备身份与长期配对令牌的持久化（令牌存放在 Keychain）。
enum PeerStore {

    private static let service = "com.micphone.token"
    private static let tokenAccount = "paired-token"

    static var deviceId: String {
        if let existing = UserDefaults.standard.string(forKey: "micphone.deviceId"), !existing.isEmpty {
            return existing
        }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: "micphone.deviceId")
        return value
    }

    static var deviceName: String {
        if let saved = UserDefaults.standard.string(forKey: "micphone.deviceName"), !saved.isEmpty {
            return saved
        }
        let name = UIDevice.current.name
        return name.isEmpty ? "iPhone" : name
    }

    static var modelName: String {
        "\(UIDevice.current.model) / iOS \(UIDevice.current.systemVersion)"
    }

    static func saveToken(_ token: Data) {
        deleteToken()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount,
            kSecValueData as String: token,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func loadToken() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func deleteToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}
