import Foundation

/// Native producer side of the already-defined, private protected intake.
/// The caller supplies an independently approved HTTPS origin and obtains
/// a short-lived GitHub OIDC token inside that protected runner, never from
/// the app or a Home Assistant pairing. Nothing here mounts the Worker.
struct MacCanaryProtectedSender: Sendable {
    typealias Wire = DJConnectMacCanaryWire
    private let origin: URL
    private let oidc: @Sendable (String) async throws -> String
    private let transport: @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)

    init(approvalOrigin: String, trustedOrigin: String,
         oidc: @escaping @Sendable (String) async throws -> String) throws {
        origin = try Self.endpointOrigin(approvalOrigin, trustedOrigin: trustedOrigin)
        self.oidc = oidc
        transport = Self.liveHTTPS
    }

    #if OFFLINE_MAC_RUNTIME_WITNESS_FIXTURE
    init(approvalOrigin: String, trustedOrigin: String, oidc: @escaping @Sendable (String) async throws -> String,
         offline: @escaping @Sendable (URLRequest) async throws -> (HTTPURLResponse, Data)) throws {
        origin = try Self.endpointOrigin(approvalOrigin, trustedOrigin: trustedOrigin)
        self.oidc = oidc
        transport = offline
    }
    #endif

    func uses(approvedOrigin: String) -> Bool { origin.absoluteString == approvedOrigin }

    func send(path: String, oidcAudience: String, sealedBody: Data) async throws -> Data {
        guard path == MacCanaryProtectedBroker.path, sealedBody.count <= 4_096,
              let fields = try JSONSerialization.jsonObject(with: sealedBody) as? [String: Any],
              Set(fields.keys) == ["binding","witness","signature_b64url","reservation_receipt","reservation_receipt_signature_b64url"],
              try MacRuntimeWitness.canonical(fields) == sealedBody,
              let binding = fields["binding"] as? [String: Any],
              oidcAudience == MacCanaryProtectedBroker.audiencePrefix + Wire.digest(try MacRuntimeWitness.canonical(binding))
        else { throw Wire.Failure.invalid }
        return try await exchange(path:path,body:sealedBody,audience:oidcAudience,responseLimit:512)
    }

    func sendPhase(path: String, body: Data) async throws -> Data {
        let ready = path == MacCanaryProtectedPhases.readyPath
        guard ready || path == MacCanaryProtectedPhases.reservePath,
              body.count <= 4_096, let fields = try JSONSerialization.jsonObject(with:body) as? [String:Any],
              try MacRuntimeWitness.canonical(fields) == body else { throw Wire.Failure.invalid }
        let base = Set(["version","phase","probe_nonce","grant","grant_signature_b64url"])
        let pending = Set(["pending","ready_receipt","ready_receipt_signature_b64url"])
        guard Set(fields.keys) == (ready ? base : base.union(pending)),
              fields["phase"] as? String == (ready ? "ready" : "reserve_pending_original")
        else { throw Wire.Failure.invalid }
        return try await exchange(path:path,body:body,
            audience:MacCanaryProtectedBroker.audiencePrefix + Wire.digest(body),responseLimit:1_024)
    }

    private func exchange(path: String, body: Data, audience: String, responseLimit: Int) async throws -> Data {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else { throw Wire.Failure.invalid }
        components.percentEncodedPath = path
        guard let destination = components.url else { throw Wire.Failure.invalid }
        try Task.checkCancellation()
        let token = try await oidc(audience)
        guard token.utf8.count <= 8_192, token.range(of: #"\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z"#,
                                                  options: .regularExpression) != nil else { throw Wire.Failure.invalid }
        try Task.checkCancellation()
        var request = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (response, bytes) = try await transport(request)
        guard response.url == destination, response.statusCode == 200,
              response.mimeType?.lowercased() == "application/json",
              response.value(forHTTPHeaderField: "Cache-Control") == "no-store",
              !bytes.isEmpty, bytes.count <= responseLimit else { throw Wire.Failure.closed }
        return bytes
    }

    private static func endpointOrigin(_ approved: String, trustedOrigin: String) throws -> URL {
        guard approved == trustedOrigin, let c = URLComponents(string: approved), c.scheme == "https",
              let host = c.host, !host.isEmpty, c.path.isEmpty, c.query == nil, c.fragment == nil,
              c.user == nil, c.password == nil, c.port == nil,
              // The private endpoint is explicitly configured, not the public
              // product Worker endpoint or an app-supplied redirect.
              host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn:".")) != "api.djconnect.dev", let url = c.url, url.absoluteString == approved
              else { throw Wire.Failure.invalid }
        return url
    }

    private final class DenyRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func liveHTTPS(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let channel = URLSession(configuration: config, delegate: DenyRedirects(), delegateQueue: nil)
        defer { channel.invalidateAndCancel() }
        let limit = request.url?.path == MacCanaryProtectedBroker.path ? 512 : 1_024
        let (stream, raw) = try await channel.bytes(for: request)
        guard let response = raw as? HTTPURLResponse, response.url == request.url, response.statusCode == 200,
              response.expectedContentLength <= limit else { throw Wire.Failure.closed }
        var result = Data()
        for try await byte in stream {
            guard result.count < limit else { throw Wire.Failure.closed }
            result.append(byte)
        }
        return (response, result)
    }
}
