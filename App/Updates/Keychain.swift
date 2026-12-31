import Foundation
import Security

/// The GitHub token earlier versions needed while the repo was private. It is
/// no longer read or used; all that is left is telling the user one is still
/// saved and removing it when they ask.
enum SavedGitHubToken {
    private static var query: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.debroye.sweep.updater",
        kSecAttrAccount as String: "github-token",
    ] }

    /// Finds the item without reading the secret, so macOS never prompts.
    static var exists: Bool {
        SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
