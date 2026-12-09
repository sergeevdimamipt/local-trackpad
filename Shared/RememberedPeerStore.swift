import Foundation
import Security

protocol RememberedPeerStore {
    func load() throws -> PairingCode?
    func save(_ code: PairingCode) throws
    func remove() throws
}

struct KeychainPeerStore: RememberedPeerStore {
    private enum StoreError: Error {
        case keychain(OSStatus)
        case invalidCredential
    }

    private let account: String

    init(account: String) {
        self.account = account
    }

    func load() throws -> PairingCode? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        guard let data = result as? Data, data.count == PairingCode.wireByteCount,
              let text = String(data: data, encoding: .ascii),
              let code = PairingCode(text), code.text == text else { throw StoreError.invalidCredential }
        return code
    }

    func save(_ code: PairingCode) throws {
        let data = Data(code.text.utf8)
        var attributes = query
        attributes[kSecValueData as String] = data
        #if os(iOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updates = [kSecValueData as String: data]
            let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
            guard updateStatus == errSecSuccess else { throw StoreError.keychain(updateStatus) }
        } else if status != errSecSuccess {
            throw StoreError.keychain(status)
        }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StoreError.keychain(status) }
    }

    private var query: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.trackpad.remembered-peer",
            kSecAttrAccount as String: account,
        ]
        #if os(iOS)
        query[kSecAttrSynchronizable as String] = false
        #endif
        return query
    }
}
