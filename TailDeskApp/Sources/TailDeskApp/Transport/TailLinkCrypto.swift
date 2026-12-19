import CryptoKit
import Foundation

/// Per-session X25519 key exchange + HKDF-SHA256 key derivation + hardware-accelerated AES-256-GCM
/// with 16-byte header AAD authentication and a derived 128-bit `ctrlKey` (SipHash-2-4 truncated 24-bit MAC)
/// for authenticating lightweight control datagrams (`ping`, `pong`, `ack`, `nack`, `feedback`, `bye`).
struct TailLinkSessionCipher: @unchecked Sendable {
    let txKey: SymmetricKey
    let rxKey: SymmetricKey
    let sessionTag: UInt32
    let ctrlKey0: UInt64
    let ctrlKey1: UInt64

    /// Role byte prevents nonce collision even when both peers reuse sequence/frame IDs.
    let txRole: UInt8
    let rxRole: UInt8

    static func generateKeyPair() -> (privateKey: Curve25519.KeyAgreement.PrivateKey, publicKeyBase64: String) {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let pub = priv.publicKey.rawRepresentation.base64EncodedString()
        return (priv, pub)
    }

    static func derive(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKeyBase64: String,
        sessionID: String,
        isHost: Bool,
        transcriptHash: Data? = nil
    ) -> TailLinkSessionCipher? {
        guard let peerData = Data(base64Encoded: peerPublicKeyBase64),
              let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerData),
              let shared = try? localPrivateKey.sharedSecretFromKeyAgreement(with: peerPub) else {
            return nil
        }
        let salt = transcriptHash ?? Data("TailLink-v5:\(sessionID)".utf8)
        let hostToClient = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("host->client".utf8),
            outputByteCount: 32
        )
        let clientToHost = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("client->host".utf8),
            outputByteCount: 32
        )
        let tagKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("session-tag".utf8),
            outputByteCount: 4
        )
        let tag: UInt32 = tagKey.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self)
        }
        let ctrlKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: Data("ctrl-auth".utf8),
            outputByteCount: 16
        )
        let (ck0, ck1): (UInt64, UInt64) = ctrlKey.withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
             raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        }
        if isHost {
            return TailLinkSessionCipher(txKey: hostToClient, rxKey: clientToHost, sessionTag: tag, ctrlKey0: ck0, ctrlKey1: ck1, txRole: 1, rxRole: 2)
        } else {
            return TailLinkSessionCipher(txKey: clientToHost, rxKey: hostToClient, sessionTag: tag, ctrlKey0: ck0, ctrlKey1: ck1, txRole: 2, rxRole: 1)
        }
    }

    /// Derives a deterministic non-zero session tag even in plaintext LAN/Tailscale mode.
    static func plaintextSessionTag(sessionID: String) -> UInt32 {
        let digest = SHA256.hash(data: Data("TailLink-tag:\(sessionID)".utf8))
        let val = digest.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return val == 0 ? 0x544C_4B32 : val
    }

    /// Derives a deterministic 128-bit control-MAC key in plaintext LAN/Tailscale mode.
    static func plaintextCtrlKey(sessionID: String) -> (UInt64, UInt64) {
        let digest = SHA256.hash(data: Data("TailLink-ctrl-auth:\(sessionID)".utf8))
        return digest.withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
             raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        }
    }

    /// Zero-allocation keyed SipHash-2-4 truncated to 24 bits over control packet header fields.
    /// Authenticates `(type, flags, id, shard, total, payloadLen)` in ~10ns with zero heap allocations.
    @inline(__always)
    static func ctrlMac24(
        k0: UInt64,
        k1: UInt64,
        type: UInt8,
        flags: UInt8,
        id: UInt32,
        shard: UInt16,
        total: UInt16,
        payloadLen: UInt16
    ) -> UInt32 {
        var v0: UInt64 = k0 ^ 0x736f6d6570736575
        var v1: UInt64 = k1 ^ 0x646f72616e646f6d
        var v2: UInt64 = k0 ^ 0x6c7967656e657261
        var v3: UInt64 = k1 ^ 0x7465646279746573

        @inline(__always)
        func sipRound() {
            v0 &+= v1; v1 = (v1 << 13) | (v1 >> 51); v1 ^= v0; v0 = (v0 << 32) | (v0 >> 32)
            v2 &+= v3; v3 = (v3 << 16) | (v3 >> 48); v3 ^= v2
            v0 &+= v3; v3 = (v3 << 21) | (v3 >> 43); v3 ^= v0
            v2 &+= v1; v1 = (v1 << 17) | (v1 >> 47); v1 ^= v2; v2 = (v2 << 32) | (v2 >> 32)
        }

        let m0: UInt64 = UInt64(type)
            | (UInt64(flags) << 8)
            | (UInt64(id) << 16)
            | (UInt64(shard) << 48)
        let m1: UInt64 = UInt64(total)
            | (UInt64(payloadLen) << 16)
            | (UInt64(12) << 56)

        v3 ^= m0; sipRound(); sipRound(); v0 ^= m0
        v3 ^= m1; sipRound(); sipRound(); v0 ^= m1
        v2 ^= 0xff
        sipRound(); sipRound(); sipRound(); sipRound()
        return UInt32((v0 ^ v1 ^ v2 ^ v3) & 0x00FF_FFFF)
    }

    /// Seals plaintext into `out` as `[ciphertext][16-byte GCM tag]`, authenticating `aad` (header bytes).
    /// `id` MUST be strictly unique per `(txRole, msgType, shard)` — including monotonic audio/video/reliable IDs.
    @inline(__always)
    func seal(
        plaintext: UnsafeRawPointer,
        length: Int,
        aad: UnsafeRawPointer,
        aadLength: Int,
        msgType: UInt8,
        id: UInt32,
        shard: UInt16,
        nonceFlags: UInt8,
        into out: UnsafeMutablePointer<UInt8>
    ) -> Int {
        var n = (
            txRole, msgType, nonceFlags,
            UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF), UInt8((id >> 16) & 0xFF), UInt8((id >> 24) & 0xFF),
            UInt8(shard & 0xFF), UInt8(shard >> 8),
            UInt8(0), UInt8(0), UInt8(0)
        )
        return withUnsafeBytes(of: &n) { nRaw in
            guard let nonce = try? AES.GCM.Nonce(data: nRaw),
                  let sealed = try? AES.GCM.seal(
                    UnsafeRawBufferPointer(start: plaintext, count: length),
                    using: txKey,
                    nonce: nonce,
                    authenticating: UnsafeRawBufferPointer(start: aad, count: aadLength)
                  ) else {
                return -1
            }
            sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: length))
            sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: out.advanced(by: length), count: 16))
            return length + 16
        }
    }

    /// Opens `[ciphertext][16-byte GCM tag]` into `out`, verifying `aad` (header bytes).
    @inline(__always)
    func open(
        sealed: UnsafeRawPointer,
        sealedLength: Int,
        aad: UnsafeRawPointer,
        aadLength: Int,
        msgType: UInt8,
        id: UInt32,
        shard: UInt16,
        nonceFlags: UInt8,
        into out: UnsafeMutablePointer<UInt8>
    ) -> Int {
        guard sealedLength >= 16 else { return -1 }
        let ctLen = sealedLength - 16
        var n = (
            rxRole, msgType, nonceFlags,
            UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF), UInt8((id >> 16) & 0xFF), UInt8((id >> 24) & 0xFF),
            UInt8(shard & 0xFF), UInt8(shard >> 8),
            UInt8(0), UInt8(0), UInt8(0)
        )
        return withUnsafeBytes(of: &n) { nRaw in
            guard let nonce = try? AES.GCM.Nonce(data: nRaw),
                  let box = try? AES.GCM.SealedBox(
                    nonce: nonce,
                    ciphertext: UnsafeRawBufferPointer(start: sealed, count: ctLen),
                    tag: UnsafeRawBufferPointer(start: sealed.advanced(by: ctLen), count: 16)
                  ),
                  let plain = try? AES.GCM.open(
                    box,
                    using: rxKey,
                    authenticating: UnsafeRawBufferPointer(start: aad, count: aadLength)
                  ) else {
                return -1
            }
            plain.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: plain.count))
            return plain.count
        }
    }

    /// Frame-level hardware AES-256-GCM encryption:
    /// Encrypts `[ptsUs(8B) + HEVC AU]` ONCE per video frame into `out` as `[ciphertext][16-byte GCM tag]`,
    /// authenticating `[frameID(4B LE), isKeyframe(1B), plainLen(4B LE)]` as AAD.
    /// Eliminates N-per-frame CryptoKit allocations & tags (up to 155× fewer GCM ops on 4K IDR frames),
    /// while remaining 100% linear with Interleaved XOR FEC over ciphertext shards.
    @inline(__always)
    func sealFrame(
        plaintext: UnsafeRawPointer,
        length: Int,
        frameID: UInt32,
        isKeyframe: Bool,
        into out: UnsafeMutablePointer<UInt8>
    ) -> Int {
        var n = (
            txRole, UInt8(1), UInt8(0xF0 | (isKeyframe ? 1 : 0)),
            UInt8(frameID & 0xFF), UInt8((frameID >> 8) & 0xFF), UInt8((frameID >> 16) & 0xFF), UInt8((frameID >> 24) & 0xFF),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        let len32 = UInt32(length)
        var aad = (
            UInt8(frameID & 0xFF), UInt8((frameID >> 8) & 0xFF), UInt8((frameID >> 16) & 0xFF), UInt8((frameID >> 24) & 0xFF),
            UInt8(isKeyframe ? 1 : 0),
            UInt8(len32 & 0xFF), UInt8((len32 >> 8) & 0xFF), UInt8((len32 >> 16) & 0xFF), UInt8((len32 >> 24) & 0xFF)
        )
        return withUnsafeBytes(of: &n) { nRaw in
            withUnsafeBytes(of: &aad) { aadRaw in
                guard let nonce = try? AES.GCM.Nonce(data: nRaw),
                      let sealed = try? AES.GCM.seal(
                        UnsafeRawBufferPointer(start: plaintext, count: length),
                        using: txKey,
                        nonce: nonce,
                        authenticating: aadRaw
                      ) else {
                    return -1
                }
                sealed.ciphertext.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: length))
                sealed.tag.copyBytes(to: UnsafeMutableRawBufferPointer(start: out.advanced(by: length), count: 16))
                return length + 16
            }
        }
    }

    /// Frame-level hardware AES-256-GCM decryption & authentication for reassembled video frames.
    @inline(__always)
    func openFrame(
        sealed: UnsafeRawPointer,
        sealedLength: Int,
        frameID: UInt32,
        isKeyframe: Bool,
        into out: UnsafeMutablePointer<UInt8>
    ) -> Int {
        guard sealedLength >= 16 else { return -1 }
        let ctLen = sealedLength - 16
        var n = (
            rxRole, UInt8(1), UInt8(0xF0 | (isKeyframe ? 1 : 0)),
            UInt8(frameID & 0xFF), UInt8((frameID >> 8) & 0xFF), UInt8((frameID >> 16) & 0xFF), UInt8((frameID >> 24) & 0xFF),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        let len32 = UInt32(ctLen)
        var aad = (
            UInt8(frameID & 0xFF), UInt8((frameID >> 8) & 0xFF), UInt8((frameID >> 16) & 0xFF), UInt8((frameID >> 24) & 0xFF),
            UInt8(isKeyframe ? 1 : 0),
            UInt8(len32 & 0xFF), UInt8((len32 >> 8) & 0xFF), UInt8((len32 >> 16) & 0xFF), UInt8((len32 >> 24) & 0xFF)
        )
        return withUnsafeBytes(of: &n) { nRaw in
            withUnsafeBytes(of: &aad) { aadRaw in
                guard let nonce = try? AES.GCM.Nonce(data: nRaw),
                      let box = try? AES.GCM.SealedBox(
                        nonce: nonce,
                        ciphertext: UnsafeRawBufferPointer(start: sealed, count: ctLen),
                        tag: UnsafeRawBufferPointer(start: sealed.advanced(by: ctLen), count: 16)
                      ),
                      let plain = try? AES.GCM.open(
                        box,
                        using: rxKey,
                        authenticating: aadRaw
                      ) else {
                    return -1
                }
                plain.copyBytes(to: UnsafeMutableRawBufferPointer(start: out, count: plain.count))
                return plain.count
            }
        }
    }
}
