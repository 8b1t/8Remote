import Foundation
import CryptoKit

struct HandshakeMessage: Codable {
    let v: Int
    let role: String
    let nonce: Data
    let proof: Data
}

enum SessionCrypto {
    static let viewerLabel = "8Remote/v1/viewer\n"
    static let hostLabel = "8Remote/v1/host\n"
    static let viewerDirection = "8Remote/v1/viewer-to-host"
    static let hostDirection = "8Remote/v1/host-to-viewer"

    static func hello(secret: Data, nonce: Data) throws -> HandshakeMessage {
        guard secret.count == 32, nonce.count == 32 else { throw RemoteError.invalid("Invalid key material.") }
        return HandshakeMessage(v: 1, role: "viewer", nonce: nonce, proof: Data(HMAC<SHA256>.authenticationCode(for: Data(viewerLabel.utf8) + nonce, using: SymmetricKey(data: secret))))
    }
    static func verifyViewer(_ hello: HandshakeMessage, secret: Data) -> Bool {
        hello.v == 1 && hello.role == "viewer" && hello.nonce.count == 32 && hello.proof.count == 32 && secret.count == 32 && HMAC<SHA256>.isValidAuthenticationCode(hello.proof, authenticating: Data(viewerLabel.utf8) + hello.nonce, using: SymmetricKey(data: secret))
    }
    static func response(secret: Data, viewerNonce: Data, hostNonce: Data) throws -> HandshakeMessage {
        guard secret.count == 32, viewerNonce.count == 32, hostNonce.count == 32 else { throw RemoteError.invalid("Invalid key material.") }
        return HandshakeMessage(v: 1, role: "host", nonce: hostNonce, proof: Data(HMAC<SHA256>.authenticationCode(for: Data(hostLabel.utf8) + viewerNonce + hostNonce, using: SymmetricKey(data: secret))))
    }
    static func verifyHost(_ response: HandshakeMessage, secret: Data, viewerNonce: Data) -> Bool {
        response.v == 1 && response.role == "host" && response.nonce.count == 32 && response.proof.count == 32 && secret.count == 32 && viewerNonce.count == 32 && HMAC<SHA256>.isValidAuthenticationCode(response.proof, authenticating: Data(hostLabel.utf8) + viewerNonce + response.nonce, using: SymmetricKey(data: secret))
    }
    static func key(secret: Data, viewerNonce: Data, hostNonce: Data, direction: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: viewerNonce + hostNonce, info: Data(direction.utf8), outputByteCount: 32)
    }
}

final class CipherDirection {
    private let key: SymmetricKey
    private let context: Data
    private(set) var sequence: UInt64 = 0
    init(key: SymmetricKey, label: String) { self.key = key; self.context = Data(label.utf8) }
    private func nonceData() throws -> Data {
        guard sequence < UInt64.max else { throw RemoteError.invalid("Session sequence exhausted.") }
        var nonce = Data(repeating: 0, count: 4); nonce.appendBE(sequence); return nonce
    }
    func seal(_ plaintext: Data) throws -> Data {
        let nonce = try ChaChaPoly.Nonce(data: nonceData())
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: context)
        sequence += 1
        return box.combined
    }
    func open(_ ciphertext: Data) throws -> Data {
        guard ciphertext.count >= 28 else { throw RemoteError.invalid("Encrypted frame is truncated.") }
        let nonce = try nonceData()
        guard Data(ciphertext.prefix(12)) == nonce else { throw RemoteError.invalid("Out-of-order or replayed frame.") }
        let box = try ChaChaPoly.SealedBox(combined: ciphertext)
        let plaintext = try ChaChaPoly.open(box, using: key, authenticating: context)
        sequence += 1
        return plaintext
    }
}
