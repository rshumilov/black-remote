import CryptoKit
import Foundation
import Security

// Only the fresh, unsaved code can travel through this path. The user still has
// to allow the connection in the visible host UI. Never export a Keychain item.
struct Invitation {
  let directory: URL
  let fingerprint: String

  static var requested: Invitation? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--prepare-white"), args.count > i + 1 else { return nil }
    let base = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
    return Invitation(
      directory: base.appendingPathComponent("invite", isDirectory: true),
      fingerprint: args[i + 1])
  }

  func seal(_ freshKey: Data) throws {
    let der = try Data(contentsOf: directory.appendingPathComponent("white.der"))
    let digest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeyClass: kSecAttrKeyClassPublic,
    ]
    let code = freshKey.base64EncodedData()
    guard digest == fingerprint, freshKey.count == 32, code.count == 44,
      let pub = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil),
      SecKeyGetBlockSize(pub) == 384,
      SecKeyIsAlgorithmSupported(pub, .encrypt, .rsaEncryptionOAEPSHA1),
      let envelope = SecKeyCreateEncryptedData(pub, .rsaEncryptionOAEPSHA1, code as CFData, nil)
        as Data?,
      envelope.count == 384
    else { throw CocoaError(.fileWriteUnknown) }
    try envelope.write(
      to: directory.appendingPathComponent("BlackRemote-White.pair.enc"),
      options: .withoutOverwriting)
  }
}
