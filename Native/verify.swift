import CryptoKit
import Foundation
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: try String(contentsOfFile:"sparkle.pub",encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines))!)
let data = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]),options:.mappedIfSafe)
guard let signature = Data(base64Encoded:CommandLine.arguments[2]), key.isValidSignature(signature,for:data) else {exit(1)}
