import CryptoKit
import Foundation

let args = CommandLine.arguments
let data = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
guard let signature = Data(base64Encoded: args[2]),
      let raw = Data(base64Encoded: args[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
      key.isValidSignature(signature, for: data) else {
    FileHandle.standardError.write(Data("Archive does not match SUPublicEDKey\n".utf8))
    exit(1)
}
