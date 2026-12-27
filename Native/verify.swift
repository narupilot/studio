import CryptoKit
import Foundation

func reject(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else { reject("Expected a file path and an Ed25519 signature") }
let encoded = try String(contentsOfFile: "sparkle.pub", encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let raw = Data(base64Encoded: encoded), raw.count == 32,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
    reject("Invalid pinned update public key")
}
guard let signature = Data(base64Encoded: arguments[2]), signature.count == 64 else {
    reject("Invalid Ed25519 signature encoding")
}
let content = try Data(contentsOf: URL(fileURLWithPath: arguments[1]), options: .mappedIfSafe)
guard key.isValidSignature(signature, for: content) else {
    reject("Update signature verification failed")
}
