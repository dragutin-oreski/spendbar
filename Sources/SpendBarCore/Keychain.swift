import Foundation
import Security

public enum KeychainError: Error, Equatable {
    /// No item with that service/account. The credential chain moves on to the next step.
    case itemNotFound
    /// The item exists but this process was not allowed to read it (user hit Deny, or no UI available).
    /// The chain must STOP here rather than fall through and silently pick up another account.
    case accessDenied(status: Int32)
    case unexpected(status: Int32)
    case toolFailed(String)
}

/// Abstracted so the credential chain can be unit-tested with a fake.
public protocol KeychainReader: Sendable {
    func readGenericPassword(service: String, account: String) throws -> Data
}

/// Security.framework reader. Triggers the standard "X wants to access ..." prompt the first time a
/// given code signature reads each item; with a stable signing identity that is once per item.
/// Measured ~4s per read from a self-signed binary on macOS 26, so it is opt-in (`--via secitem`).
public struct SecItemKeychainReader: KeychainReader {
    public init() {}

    public func readGenericPassword(service: String, account: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.unexpected(status: status) }
            return data
        case errSecItemNotFound:
            throw KeychainError.itemNotFound
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            throw KeychainError.accessDenied(status: status)
        default:
            throw KeychainError.unexpected(status: status)
        }
    }
}

/// Default reader: shells out to /usr/bin/security. Claude Code writes its items through that same
/// tool, so it is already on each item's ACL and this path never prompts, whatever SpendBar is signed with.
public struct SecurityToolKeychainReader: KeychainReader {
    public init() {}

    /// Whether an item exists, without `-w`: only its attributes are looked up, never the secret,
    /// so this does not touch the item's access list or prompt.
    public static func itemExists(service: String, account: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-a", account]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    public func readGenericPassword(service: String, account: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-a", account, "-w"]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw KeychainError.toolFailed("could not launch /usr/bin/security: \(error.localizedDescription)")
        }
        var out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        switch process.terminationStatus {
        case 0:
            if out.last == 0x0A { out.removeLast() } // -w appends a newline
            return out
        case 44: // errSecItemNotFound
            throw KeychainError.itemNotFound
        default:
            let message = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if message.localizedCaseInsensitiveContains("could not be found") { throw KeychainError.itemNotFound }
            if message.localizedCaseInsensitiveContains("user interaction is not allowed")
                || message.localizedCaseInsensitiveContains("canceled") {
                throw KeychainError.accessDenied(status: process.terminationStatus)
            }
            throw KeychainError.toolFailed("security exited \(process.terminationStatus): \(message)")
        }
    }
}
