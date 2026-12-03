import CryptoKit
import Darwin
import Foundation
import Network
import Security

/// TLS identity for one foreground listener. The certificate is rebuilt every session
/// with the current addresses, so agents pin the public key (SPKI SHA-256), which stays
/// stable when the key comes from `LocalTLSKeyStore`. Without a key it is ephemeral.
struct LocalTLSIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let certificateDER: Data
    let publicKeySHA256: String

    static func make(privateKey: SecKey? = nil, now: Date = Date()) throws -> LocalTLSIdentity {
        let privateKey = try privateKey ?? makeEphemeralPrivateKey()
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw LocalTLSIdentityError.publicKeyUnavailable
        }
        var representationError: Unmanaged<CFError>?
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &representationError) as Data? else {
            throw LocalTLSIdentityError.publicKeyEncodingFailed(
                representationError?.takeRetainedValue().localizedDescription
            )
        }

        let signatureAlgorithm = DER.sequence(
            DER.objectIdentifier([1, 2, 840, 10045, 4, 3, 2]) // ecdsa-with-SHA256
        )
        let commonName = DER.sequence(
            DER.set(
                DER.sequence(
                    DER.objectIdentifier([2, 5, 4, 3]),
                    DER.utf8String("Photo Courier Local Session")
                )
            )
        )
        let subjectPublicKeyInfo = p256SubjectPublicKeyInfo(publicKeyData)
        let extensions = certificateExtensions()
        let serial = try randomSerialNumber()
        let notBefore = now.addingTimeInterval(-5 * 60)
        let notAfter = now.addingTimeInterval(24 * 60 * 60)
        let tbsCertificate = DER.sequence(
            DER.contextSpecific(tag: 0, contents: DER.integer(Data([2]))), // X.509 v3
            DER.integer(serial),
            signatureAlgorithm,
            commonName,
            DER.sequence(DER.utcTime(notBefore), DER.utcTime(notAfter)),
            commonName,
            subjectPublicKeyInfo,
            DER.contextSpecific(tag: 3, contents: extensions)
        )

        var signatureError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbsCertificate as CFData,
            &signatureError
        ) as Data? else {
            throw LocalTLSIdentityError.signingFailed(signatureError?.takeRetainedValue().localizedDescription)
        }
        let certificateDER = DER.sequence(
            tbsCertificate,
            signatureAlgorithm,
            DER.bitString(signature)
        )
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let identity = SecIdentityCreate(nil, certificate, privateKey)
        else {
            throw LocalTLSIdentityError.identityCreationFailed
        }

        return LocalTLSIdentity(
            identity: identity,
            certificateDER: certificateDER,
            publicKeySHA256: Self.hexSHA256(subjectPublicKeyInfo)
        )
    }

    /// SHA-256 of a P-256 certificate's DER SubjectPublicKeyInfo, as used by
    /// `curl --pinnedpubkey sha256//...`. Returns nil for other key types.
    static func publicKeySHA256(of certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes[kSecAttrKeySizeInBits] as? Int == 256,
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { return nil }
        return hexSHA256(p256SubjectPublicKeyInfo(raw))
    }

    private static func p256SubjectPublicKeyInfo(_ publicKeyData: Data) -> Data {
        DER.sequence(
            DER.sequence(
                DER.objectIdentifier([1, 2, 840, 10045, 2, 1]), // id-ecPublicKey
                DER.objectIdentifier([1, 2, 840, 10045, 3, 1, 7]) // prime256v1
            ),
            DER.bitString(publicKeyData)
        )
    }

    private static func hexSHA256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    private static func makeEphemeralPrivateKey() throws -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecAttrIsPermanent: false,
        ]
        var keyError: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError) else {
            throw LocalTLSIdentityError.keyGenerationFailed(keyError?.takeRetainedValue().localizedDescription)
        }
        return privateKey
    }

    func makeParameters(prohibitsCellular: Bool) throws -> NWParameters {
        guard let protocolIdentity = sec_identity_create(identity) else {
            throw LocalTLSIdentityError.identityCreationFailed
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)

        let tcp = NWProtocolTCP.Options()
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        if prohibitsCellular {
            parameters.prohibitedInterfaceTypes = [.cellular]
        }
        return parameters
    }

    private static func randomSerialNumber() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw LocalTLSIdentityError.randomGenerationFailed
        }
        bytes[0] &= 0x7f
        if bytes[0] == 0 { bytes[0] = 1 }
        return Data(bytes)
    }

    private static func certificateExtensions() -> Data {
        let basicConstraints = DER.sequence(
            DER.objectIdentifier([2, 5, 29, 19]),
            DER.boolean(true),
            DER.octetString(DER.sequence()) // Empty sequence means CA = false.
        )
        let keyUsage = DER.sequence(
            DER.objectIdentifier([2, 5, 29, 15]),
            DER.boolean(true),
            DER.octetString(DER.bitString(Data([0x80]), unusedBitCount: 7)) // digitalSignature
        )
        let extendedKeyUsage = DER.sequence(
            DER.objectIdentifier([2, 5, 29, 37]),
            DER.octetString(
                DER.sequence(DER.objectIdentifier([1, 3, 6, 1, 5, 5, 7, 3, 1])) // serverAuth
            )
        )

        let dnsNames = (["localhost"] + LocalNetworkAddressResolver.localHostnameAliases())
            .filter { $0.unicodeScalars.allSatisfy(\.isASCII) }
            .uniqued()
            .map { DER.contextSpecificPrimitive(tag: 2, contents: Data($0.utf8)) }
        let ipAddresses = (["127.0.0.1", "::1"] + LocalNetworkAddressResolver.localAddresses(directConnectionOnly: true))
            .uniqued()
            .compactMap(ipAddressData)
            .map { DER.contextSpecificPrimitive(tag: 7, contents: $0) }
        let subjectAlternativeName = DER.sequence(
            DER.objectIdentifier([2, 5, 29, 17]),
            DER.octetString(DER.sequence(dnsNames + ipAddresses))
        )

        return DER.sequence(
            basicConstraints,
            keyUsage,
            extendedKeyUsage,
            subjectAlternativeName
        )
    }

    private static func ipAddressData(_ value: String) -> Data? {
        var ipv4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return withUnsafeBytes(of: ipv4) { Data($0) }
        }
        var ipv6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return withUnsafeBytes(of: ipv6) { Data($0) }
        }
        return nil
    }
}

/// Keeps the listener's P-256 private key in this device's Keychain so the public-key
/// pin an agent was given once stays valid across foreground sessions. ThisDeviceOnly keeps
/// it out of backups and device migration; it is only readable while the device is unlocked.
enum LocalTLSKeyStore {
    private static let applicationTag = Data("com.yufeng.PhotoMetadataAgent.tls-key.v1".utf8)

    static func loadOrCreate() throws -> SecKey {
        if let existing = try load() { return existing }
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [], nil
        ) else {
            throw LocalTLSIdentityError.keyGenerationFailed("Unable to create Keychain access control.")
        }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [
                kSecAttrIsPermanent: true,
                kSecAttrApplicationTag: applicationTag,
                kSecAttrAccessControl: access,
            ] as [CFString: Any],
        ]
        var keyError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError) else {
            throw LocalTLSIdentityError.keyGenerationFailed(keyError?.takeRetainedValue().localizedDescription)
        }
        return key
    }

    private static func load() throws -> SecKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag: applicationTag,
            kSecReturnRef: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let item, CFGetTypeID(item) == SecKeyGetTypeID() else {
                throw LocalTLSIdentityError.keychainFailed(errSecInternalError)
            }
            return (item as! SecKey)
        case errSecItemNotFound:
            return nil
        default:
            throw LocalTLSIdentityError.keychainFailed(status)
        }
    }
}

enum LocalTLSIdentityError: LocalizedError {
    case randomGenerationFailed
    case keychainFailed(OSStatus)
    case keyGenerationFailed(String?)
    case publicKeyUnavailable
    case publicKeyEncodingFailed(String?)
    case signingFailed(String?)
    case identityCreationFailed

    var errorDescription: String? {
        switch self {
        case .randomGenerationFailed:
            "Unable to generate secure random bytes."
        case .keychainFailed(let status):
            "Unable to read the TLS key from the Keychain (\(status))."
        case .keyGenerationFailed(let detail):
            detail ?? "Unable to generate the TLS private key."
        case .publicKeyUnavailable:
            "Unable to derive the TLS public key."
        case .publicKeyEncodingFailed(let detail):
            detail ?? "Unable to encode the TLS public key."
        case .signingFailed(let detail):
            detail ?? "Unable to sign the TLS certificate."
        case .identityCreationFailed:
            "Unable to create the TLS identity."
        }
    }
}

private enum DER {
    static func sequence(_ values: Data...) -> Data { tagged(0x30, contents: joined(values)) }
    static func sequence(_ values: [Data]) -> Data { tagged(0x30, contents: joined(values)) }
    static func set(_ values: Data...) -> Data { tagged(0x31, contents: joined(values)) }
    static func integer(_ value: Data) -> Data { tagged(0x02, contents: value) }
    static func utf8String(_ value: String) -> Data { tagged(0x0c, contents: Data(value.utf8)) }
    static func bitString(_ value: Data) -> Data { tagged(0x03, contents: Data([0]) + value) }
    static func bitString(_ value: Data, unusedBitCount: UInt8) -> Data {
        precondition(unusedBitCount < 8)
        return tagged(0x03, contents: Data([unusedBitCount]) + value)
    }
    static func boolean(_ value: Bool) -> Data { tagged(0x01, contents: Data([value ? 0xff : 0x00])) }
    static func octetString(_ value: Data) -> Data { tagged(0x04, contents: value) }
    static func contextSpecific(tag: UInt8, contents: Data) -> Data { tagged(0xa0 | tag, contents: contents) }
    static func contextSpecificPrimitive(tag: UInt8, contents: Data) -> Data { tagged(0x80 | tag, contents: contents) }

    static func utcTime(_ value: Date) -> Data {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return tagged(0x17, contents: Data(formatter.string(from: value).utf8))
    }

    static func objectIdentifier(_ components: [UInt64]) -> Data {
        precondition(components.count >= 2)
        var body = Data([UInt8(components[0] * 40 + components[1])])
        for component in components.dropFirst(2) {
            var encoded = [UInt8(component & 0x7f)]
            var remaining = component >> 7
            while remaining > 0 {
                encoded.insert(UInt8(remaining & 0x7f) | 0x80, at: 0)
                remaining >>= 7
            }
            body.append(contentsOf: encoded)
        }
        return tagged(0x06, contents: body)
    }

    private static func tagged(_ tag: UInt8, contents: Data) -> Data {
        Data([tag]) + length(contents.count) + contents
    }

    private static func length(_ count: Int) -> Data {
        if count < 128 { return Data([UInt8(count)]) }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    private static func joined(_ values: [Data]) -> Data {
        values.reduce(into: Data()) { $0.append($1) }
    }
}

private extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
