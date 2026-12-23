import Foundation
import Security

enum ChatGPTAuthIdentity {
    private static func decoded(_ part: String) throws -> Data {
        let base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding), !data.isEmpty else { throw ChatGPTAuthError.identity }
        return data
    }

    /// Security.framework imports RSA public keys in PKCS#1 DER form.
    private static func der(_ tag: UInt8, _ bytes: Data) throws -> Data {
        var value = bytes
        if tag == 2, let first = bytes.first, first >= 128 { value.insert(0, at: 0) }
        let n = value.count
        guard n <= 65535 else { throw ChatGPTAuthError.identity }
        var output = Data([tag])
        if n < 128 { output.append(UInt8(n)) }
        else if n < 256 { output.append(contentsOf: [0x81, UInt8(n)]) }
        else { output.append(contentsOf: [0x82, UInt8(n >> 8), UInt8(n & 255)]) }
        return output + value
    }

    // Only used for routing after token exchange. Identity verification below
    // always uses the signed ID token and the original login nonce.
    static func accountID(_ token: String) -> String? {
        let parts = token.components(separatedBy: ".")
        guard parts.count == 3, let bytes = try? decoded(parts[1]),
              let claims = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let orgs = claims["organizations"] as? [[String: Any]]
        let value = (claims["chatgpt_account_id"] as? String) ?? (auth?["chatgpt_account_id"] as? String)
            ?? (orgs?.first?["id"] as? String)
        guard let value, !value.isEmpty, value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        return value
    }

    static func subject(idToken: String, client: String, nonce: String) async throws -> String {
        let parts = idToken.components(separatedBy: ".")
        guard parts.count == 3,
              let header = try JSONSerialization.jsonObject(with: decoded(parts[0])) as? [String: Any],
              header["alg"] as? String == "RS256", let kid = header["kid"] as? String
        else { throw ChatGPTAuthError.identity }
        let url = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = document["keys"] as? [[String: Any]],
              let jwk = keys.first(where: { $0["kid"] as? String == kid }),
              jwk["kty"] as? String == "RSA", jwk["alg"] as? String == "RS256",
              let n = jwk["n"] as? String, let e = jwk["e"] as? String
        else { throw ChatGPTAuthError.identity }
        let keyData = try der(0x30, der(2, decoded(n)) + der(2, decoded(e)))
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        let message = Data((parts[0] + "." + parts[1]).utf8)
        guard let key = SecKeyCreateWithData(keyData as CFData, attrs as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData,
                                    try decoded(parts[2]) as CFData, nil),
              let claims = try JSONSerialization.jsonObject(with: decoded(parts[1])) as? [String: Any],
              claims["iss"] as? String == "https://auth.openai.com",
              claims["nonce"] as? String == nonce,
              let expiry = claims["exp"] as? Double, expiry > Date().timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty
        else { throw ChatGPTAuthError.identity }
        let audiences = (claims["aud"] as? [String]) ?? [claims["aud"] as? String ?? ""]
        guard audiences.contains(client), (claims["azp"] as? String ?? client) == client,
              audiences.count == 1 || claims["azp"] as? String == client else { throw ChatGPTAuthError.identity }
        return subject
    }
}
