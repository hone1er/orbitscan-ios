// SPDX-License-Identifier: MPL-2.0
import Foundation
import Security

/// Studio API tokens the user chose to keep. They stay in this iPhone's Keychain: not in backups restored to another
/// device, not in iCloud. Each is filed under the Studio's public key, so no other server can ever be given it.
enum TokenStore {
    private static let service = "org.orbitscan.ios.studio-token"

    private static func query(_ studio: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: studio]
    }

    static func read(studio: String) -> String? {
        var search = query(studio)
        search[kSecReturnData] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ token: String, studio: String) -> Bool {
        delete(studio: studio)
        var item = query(studio)
        item[kSecValueData] = Data(token.utf8)
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(studio: String) {
        SecItemDelete(query(studio) as CFDictionary)
    }
}
