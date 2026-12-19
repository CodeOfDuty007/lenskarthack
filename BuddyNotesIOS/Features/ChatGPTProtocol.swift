import Foundation
import CryptoKit
import Security

/// The local, open-source client flow. The browser returns only an authorization
/// code to a temporary listener bound to this device's IPv4 loopback interface.
enum PlanIssue: LocalizedError, Equatable {
    case cancelled, callback, identity, permission, secureStorage, expired, unavailable
    case quota, transport, incomplete, noModels, unsupported, empty
    var errorDescription: String? {
        switch self {
        case .cancelled: return "Sign-in was cancelled."
        case .callback: return "The browser couldn’t return to Buddy Notes. Please start sign-in again."
        case .identity: return "We couldn't verify this ChatGPT account. Try signing in again."
        case .permission: return "ChatGPT plan access wasn’t granted. Check your permissions in ChatGPT."
        case .secureStorage: return "Unlock this device to access your saved sign-in."
        case .expired: return "Please sign in to ChatGPT again to continue."
        case .unavailable: return "ChatGPT plan usage is unavailable for this account. Check your usage settings."
        case .quota: return "You’ve reached a ChatGPT usage limit. Check your usage settings or try again later."
        case .transport: return "Couldn’t reach ChatGPT. Check your connection and try again."
        case .incomplete: return "The reply stopped before it was complete. You can try again."
        case .noModels: return "No models were listed for this account. Refresh or choose a different account."
        case .unsupported: return "ChatGPT couldn’t accept this request. Check your model or sign in again."
        case .empty: return "I couldn’t find usable meeting text for this question."
        }
    }
}

extension Data {
    fileprivate var unpaddedURL: String {
        base64EncodedString().replacingOccurrences(of:"+",with:"-")
            .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }
    fileprivate init?(base64URL: String) {
        let normal = base64URL.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        self.init(base64Encoded: normal + String(repeating:"=",count:(4 - normal.utf8.count % 4) % 4))
    }
}

enum PlanFlow {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let usage = URL(string:"https://chatgpt.com/settings/usage")!
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let firstClient = "dynamic_agent_client"
    /// A refresh can omit an unchanged grant. An explicit, narrower grant
    /// always supersedes the scopes from the previous sign-in.
    static func grantedScopes(_ scope:String?, previous:Set<String>?) throws -> Set<String> {
        let granted = scope.map { Set($0.split(separator:" ").map(String.init)) } ?? previous ?? []
        guard granted.contains("chatgpt.tokens.use.direct"), granted.contains("resource.invoke") else {
            throw PlanIssue.permission
        }
        return granted
    }
    static func random() throws -> String {
        var bytes = [UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw PlanIssue.secureStorage }
        return Data(bytes).unpaddedURL
    }
    static func form(_ fields: [String:String]) -> String {
        let allowed = CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        func escaped(_ value:String) -> String { value.addingPercentEncoding(withAllowedCharacters:allowed) ?? "" }
        return fields.keys.sorted().map { escaped($0) + "=" + escaped(fields[$0]!) }.joined(separator:"&")
    }
    struct Registration: Codable, Identifiable {
        var id: String { client }
        let client, subject: String
        let email: String?
    }
    struct Attempt {
        let redirect, state, nonce, verifier, host: String
        let previous: Registration?
        init(port:UInt16, host:String, previous:Registration?) throws {
            guard port > 0 else { throw PlanIssue.callback }
            self.redirect = "http://127.0.0.1:\(port)/auth/callback"
            self.state = try random()
            self.nonce = try random()
            self.verifier = try random()
            self.host = host
            self.previous = previous
        }
        func authorize(hint:String?) throws -> URL {
            var args = [
                "client_id":previous?.client ?? firstClient, "ext_agent_host_id":host,
                "response_type":"code", "scope":scopes, "redirect_uri":redirect,
                "resource":resource, "state":state, "nonce":nonce, "code_challenge_method":"S256",
                "code_challenge":Data(SHA256.hash(data: Data(verifier.utf8))).unpaddedURL
            ]
            if let previous {
                args["id_token_hint"] = hint
                args["login_hint"] = previous.email
            } else { args["agent_name_hint"] = "Buddy Notes" }
            guard let url = URL(string:issuer + "/api/accounts/authorize?" + form(args)) else { throw PlanIssue.callback }
            return url
        }
        func callback(_ target:String) throws -> (client:String, code:String) {
            guard target.utf8.count <= 16_384, target.hasPrefix("/auth/callback?"),
                  let c = URLComponents(string:target), c.fragment == nil,
                  let args = c.queryItems else { throw PlanIssue.callback }
            var values = [String:String]()
            for item in args {
                guard let value = item.value, values.updateValue(value,forKey:item.name) == nil else { throw PlanIssue.callback }
            }
            guard values["state"] == state else { throw PlanIssue.callback }
            if let error = values["error"] { throw error == "access_denied" ? PlanIssue.cancelled : PlanIssue.permission }
            guard let code = values["code"], !code.isEmpty,
                  let client = values["client_id"] ?? previous?.client, !client.isEmpty, client != firstClient,
                  client.utf8.count <= 256, previous == nil || previous?.client == client else { throw PlanIssue.callback }
            return (client,code)
        }
    }
    struct Keys: Decodable {
        struct Key: Decodable {
            let kty, kid, n, e: String?
            let alg, use: String?
        }
        let keys:[Key]
    }
    /// SecKey accepts an RSA public key encoded as a PKCS#1 sequence of two integers.
    private static func rsaKey(_ key:Keys.Key) -> SecKey? {
        guard key.kty == "RSA", key.use == nil || key.use == "sig", key.alg == nil || key.alg == "RS256",
              let raw = key.n, let exp = key.e, let modulus = Data(base64URL:raw), (256...1024).contains(modulus.count),
              let exponent = Data(base64URL:exp), (1...8).contains(exponent.count) else { return nil }
        func der(_ tag:UInt8, _ data:Data) -> Data {
            let n = data.count
            let count:[UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [0x81,UInt8(n)] : [0x82,UInt8(n>>8),UInt8(n&255)]
            return Data([tag]+count)+data
        }
        func integer(_ data:Data) -> Data {
            der(0x02,(data.first ?? 0) > 127 ? Data([0])+data : data)
        }
        let data = der(0x30,integer(modulus)+integer(exponent))
        return SecKeyCreateWithData(data as CFData,
          [kSecAttrKeyType:kSecAttrKeyTypeRSA, kSecAttrKeyClass:kSecAttrKeyClassPublic] as CFDictionary,nil)
    }
    static func validate(_ jwt:String, keys:Keys, client:String, expectedSubject:String?,
                         nonce:String?, now:Date = Date()) throws -> Registration {
        let parts = jwt.split(separator:".",omittingEmptySubsequences:false).map(String.init)
        guard jwt.utf8.count <= 65536, parts.count == 3,
              let header = Data(base64URL:parts[0]), let payload = Data(base64URL:parts[1]), let sig = Data(base64URL:parts[2]),
              let h = try? JSONSerialization.jsonObject(with:header) as? [String:Any], h["alg"] as? String == "RS256",
              h["crit"] == nil, let kid = h["kid"] as? String, !kid.isEmpty,
              let jwk = keys.keys.first(where: { $0.kid == kid }), let key = rsaKey(jwk),
              SecKeyVerifySignature(key,.rsaSignatureMessagePKCS1v15SHA256,Data((parts[0]+"."+parts[1]).utf8) as CFData,sig as CFData,nil),
              let claims = try? JSONSerialization.jsonObject(with:payload) as? [String:Any],
              claims["iss"] as? String == issuer, let exp = claims["exp"] as? TimeInterval, exp > now.timeIntervalSince1970,
              let sub = claims["sub"] as? String, !sub.isEmpty, expectedSubject == nil || expectedSubject == sub,
              nonce == nil || (claims["nonce"] as? String) == nonce else { throw PlanIssue.identity }
        let aud = (claims["aud"] as? [String]) ?? [claims["aud"] as? String ?? ""]
        guard aud.contains(client), (claims["azp"] == nil && aud.count == 1) || (claims["azp"] as? String) == client,
              (claims["nbf"] as? TimeInterval ?? 0) <= now.timeIntervalSince1970 + 30,
              (claims["iat"] as? TimeInterval ?? 0) <= now.timeIntervalSince1970 + 60 else { throw PlanIssue.identity }
        return Registration(client:client, subject:sub, email:claims["email"] as? String)
    }
    static func issue(_ data:Data, status:Int = 0) -> PlanIssue {
        let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] ?? [:]
        let error = (json["error"] as? [String:Any]) ?? ((json["response"] as? [String:Any])?["error"] as? [String:Any])
        let code = (error?["code"] as? String) ?? (json["error"] as? String) ?? (json["code"] as? String) ?? ""
        switch code {
        case "subscription_sharing_usage_limit_exceeded": return .quota
        case "subscription_sharing_usage_unavailable": return .unavailable
        case "invalid_grant", "invalid_token": return .expired
        case "insufficient_scope", "invalid_scope": return .permission
        default:
            switch status {
            case 401: return .expired
            case 403: return .permission
            case 429: return .quota
            case 400...499: return .unsupported
            case 500...599: return .transport
            default: return .incomplete
            }
        }
    }
    struct Stream {
        private(set) var text = ""
        private var event = [String]()
        private var byteCount = 0
        mutating func line(_ line:String) throws -> String? {
            byteCount += line.utf8.count
            guard byteCount <= 4_194_304 else { throw PlanIssue.incomplete }
            if line.hasPrefix("data:") {
                event.append(String(line.dropFirst(5)).trimmingCharacters(in:.whitespaces))
                return nil
            }
            guard line.isEmpty, !event.isEmpty else { return nil }
            let data = Data(event.joined(separator:"\n").utf8)
            event.removeAll(keepingCapacity:true)
            guard let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let type = obj["type"] as? String else { throw PlanIssue.incomplete }
            switch type {
            case "response.output_text.delta":
                if let delta = obj["delta"] as? String { text += delta }
            case "response.failed", "error", "response.incomplete", "response.cancelled":
                throw PlanFlow.issue(data)
            case "response.completed":
                guard let response = obj["response"] as? [String:Any], response["status"] as? String == "completed" else {
                    throw PlanIssue.incomplete
                }
                let output = (response["output"] as? [[String:Any]]) ?? []
                let final = output.compactMap { $0["content"] as? [[String:Any]] }.flatMap { $0 }
                    .filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined(separator:"\n")
                let answer = (final.isEmpty ? text : final).trimmingCharacters(in:.whitespacesAndNewlines)
                guard !answer.isEmpty else { throw PlanIssue.incomplete }
                return answer
            default: break
            }
            return nil
        }
    }
}
