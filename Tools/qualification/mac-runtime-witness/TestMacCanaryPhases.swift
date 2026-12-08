import CryptoKit
import Foundation

enum TestMacCanaryPhases {
    typealias B = MacCanaryProtectedBroker
    typealias W = DJConnectMacCanaryWire
    typealias P = MacCanaryProtectedPhases

    private final class Clock: @unchecked Sendable {
        private var value: Int64
        private let lock = NSLock()
        init(_ value:Int64) { self.value=value }
        func read() -> Int64 { lock.withLock { value } }
        func set(_ value:Int64) { lock.withLock { self.value=value } }
    }

    private actor API {
        enum Bad: CaseIterable { case no, signer, nonce, duplicate, transcript, expired, redirect, missingCache }
        let receiptSigner:P256.Signing.PrivateKey
        let date:Clock
        let challenge:MacRuntimeWitness.Challenge
        let bad:Bad
        let appScope: B.Approval
        var phases:[String]=[]
        var probe:String?
        var lastReady: Data?
        var savedReserved: Data?

        init(signer:P256.Signing.PrivateKey,date:Clock,challenge:MacRuntimeWitness.Challenge,
             approval:B.Approval,bad:Bad) {
            receiptSigner=signer;self.date=date;self.challenge=challenge;self.bad=bad;appScope=approval
        }

        func reply(_ request:URLRequest) throws -> (HTTPURLResponse,Data) {
            let path=request.url!.path, actual=request.httpBody!
            let object=try JSONSerialization.jsonObject(with:actual) as! [String:Any]
            let authorization=request.value(forHTTPHeaderField:"Authorization")
            precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField:"Content-Type") == "application/json")
            precondition(request.value(forHTTPHeaderField:"Cookie") == nil && request.value(forHTTPHeaderField:"Origin") == nil)
            phases.append(path)
            var reply: [String:Any]
            switch path {
            case B.path:
                let binding=object["binding"] as! [String:Any]
                let reservation=object["reservation_receipt"] as! [String:Any]
                precondition(Set(object.keys) == ["binding","witness","signature_b64url","reservation_receipt","reservation_receipt_signature_b64url"])
                precondition(authorization == "Bearer fixture." + W.digest(try! MacRuntimeWitness.canonical(binding)) + ".proof")
                let exactReservation = try MacRuntimeWitness.canonical(reservation) == savedReserved
                precondition(exactReservation)
                precondition(binding["transcript_sha256"] as? String == challenge.transcriptSHA256)
                reply=["version":1,"state":"retained","expires_at_ms":date.read()+180_000]
            case P.readyPath, P.reservePath:
                precondition(authorization == "Bearer fixture." + W.digest(actual) + ".proof")
                let nonce=object["probe_nonce"] as! String
                precondition(nonce.utf8.count == 43 && nonce != challenge.serverNonce)
                if let probe { precondition(nonce == probe) } else { probe=nonce }
                var facts=object["grant"] as! [String:Any]
                let expires=facts["expires_at_ms"] as! Int64
                let full=W.digest(try MacRuntimeWitness.canonical(facts))
                facts.removeValue(forKey:"issued_at_ms");facts.removeValue(forKey:"expires_at_ms")
                let cohort=W.digest(try MacRuntimeWitness.canonical(facts))
                let reserve = path == P.reservePath
                if reserve {
                    let before=object["ready_receipt"] as! [String:Any]
                    let exactReady = try MacRuntimeWitness.canonical(before) == lastReady
                    let readyHasSignature = object["ready_receipt_signature_b64url"] is String
                    let original=object["pending"] as! [String:Any]
                    let d = original["transcript_sha256"] as? String
                    let n = original["challenge_nonce"] as? String
                    let e = original["challenge_expires_at_ms"] as? Int64
                    let exactOriginal = d == challenge.transcriptSHA256 && n == challenge.serverNonce && e == challenge.challengeExpiresAt
                    precondition(exactReady && readyHasSignature && exactOriginal)
                }
                let expiration = reserve ? min(expires,challenge.challengeExpiresAt) : expires
                let phase=reserve ? "reserved":"ready"
                var receipt:[String:Any]=[
                    "version":1,"phase":phase,"approval_id":appScope.scope.approvalID,"cohort_sha256":cohort,
                    "grant_sha256":full,"probe_nonce":bad == .nonce ? String(repeating:"A",count:43):nonce,
                    "issued_at_ms":date.read(),"expires_at_ms":bad == .expired ? date.read()-1:expiration,
                ]
                if reserve { receipt["transcript_sha256"] = bad == .transcript ? String(repeating:"0",count:64) : challenge.transcriptSHA256 }
                let key = bad == .signer ? P256.Signing.PrivateKey() : receiptSigner
                let signed=try key.signature(for:MacRuntimeWitness.canonical([P.domain,receipt])).rawRepresentation
                reply=["version":1,"state":phase,"probe_nonce":nonce,"expires_at_ms":expiration,
                       "receipt":receipt,"receipt_signature_b64url":P.b64url(signed)]
                if reserve {
                    reply["transcript_sha256"]=receipt["transcript_sha256"]
                    savedReserved=try MacRuntimeWitness.canonical(receipt)
                } else { lastReady=try MacRuntimeWitness.canonical(receipt) }
            default: throw W.Failure.closed
            }
            // Deliberately noncanonical key order, as in the actual API response.
            var encoded=try JSONSerialization.data(withJSONObject:reply)
            if bad == .duplicate { encoded=Data(#"{"version":1,"#.utf8)+encoded.dropFirst() }
            let headers = bad == .missingCache ? ["Content-Type":"application/json"] :
                ["Content-Type":"application/json","Cache-Control":"no-store"]
            return (HTTPURLResponse(url:request.url!,statusCode:bad == .redirect ? 307 : 200,
                                    httpVersion:"HTTP/1.1",headerFields:headers)!,encoded)
        }
    }

    private static func deny(_ label:String,_ block: () async throws -> Void) async {
        do { try await block(); fatalError("accepted " + label) } catch { }
    }

    static func run(approval:B.Approval,earlierOriginal:MacRuntimeWitness.Challenge,originalBytes:Data,
                    requirements:MacRuntimeWitness.ProtectedPeerRequirements,witnessKey:P256.Signing.PrivateKey,
                    grantIssuer:P256.Signing.PrivateKey) async throws {
        let start=earlierOriginal.receivedAt
        let originalObject=try JSONSerialization.jsonObject(with:originalBytes) as! [String:Any]
        var raw=originalObject, scope=raw["challenge"] as! [String:Any]
        scope["expires_at_ms"]=start+120_500; raw["challenge"]=scope
        let original=try MacRuntimeWitness.Challenge(envelope:MacRuntimeWitness.canonical(raw),receivedAt:start+1_000)
        let grant=B.RunGrant(workflowSHA:String(repeating:"a",count:40),checkRunID:"76543",privateOrigin:"https://private-canary.invalid",
                             issuedAtMS:start-100,expiresAtMS:approval.scope.expiresAtMS)
        let issuerSHA=W.digest(grantIssuer.publicKey.x963Representation)
        let grantSignature=try grantIssuer.signature(for:grant.signingBytes(approval:approval)).rawRepresentation
        let receiptSigner=P256.Signing.PrivateKey(), receiptPublic=receiptSigner.publicKey.x963Representation
        let receiptSHA=W.digest(receiptPublic)
        let sealed=try B.seal(approval:approval,requirements:requirements,key:witnessKey,original:original,
                             observedAt:start+2_100,keyID:Data(repeating:0x37,count:32).base64EncodedString())

        for bad in API.Bad.allCases {
            let clock=Clock(start)
            let api=API(signer:receiptSigner,date:clock,challenge:original,approval:approval,bad:bad)
            let sender=try MacCanaryProtectedSender(approvalOrigin:grant.privateOrigin,trustedOrigin:grant.privateOrigin,
                oidc:{ "fixture." + $0.split(separator:":").last! + ".proof" },
                offline:{ try await api.reply($0) })
            let client=try P(approval:approval,grant:grant,grantSignature:grantSignature,receiptIssuerPublicKey:receiptPublic,
                             trustedReceiptIssuerSHA256:receiptSHA,grantIssuerSHA256:issuerSHA,sender:sender,clock:{ clock.read() })
            switch bad {
            case .no, .transcript:
                try await client.ready()
                clock.set(start+250)
                try await client.ready()
                clock.set(start+2_000)
                if bad == .transcript {
                    await deny("signed receipt for wrong transcript") { try await client.reservePendingOriginal(original) }
                } else {
                    try await client.reservePendingOriginal(original)
                    clock.set(start+2_100)
                    await deny("unwrapped legacy final") { _ = try await sender.send(path:B.path,oidcAudience:sealed.audience,sealedBody:sealed.bytes) }
                    let data=try await client.submit(path:B.path,oidcAudience:sealed.audience,sealedBody:sealed.bytes)
                    let response=try JSONSerialization.jsonObject(with:data) as? [String:Any]
                    precondition(response?["state"] as? String == "retained")
                    await deny("duplicate final") { _ = try await client.submit(path:B.path,oidcAudience:sealed.audience,sealedBody:sealed.bytes) }
                    let phases=await api.phases
                    precondition(phases == [P.readyPath,P.readyPath,P.reservePath,B.path])
                }
            default:
                await deny("foreign signer, nonce, duplicate, stale or unsafe HTTPS reply") { try await client.ready() }
            }
        }
        let first = try MacCanaryProtectedSender(approvalOrigin:grant.privateOrigin,trustedOrigin:grant.privateOrigin,
            oidc:{ _ in fatalError("no credential is available") })
        await deny("grant/witness key cannot issue phase receipts") {
            _ = try P(approval:approval,grant:grant,grantSignature:grantSignature,
                    receiptIssuerPublicKey:grantIssuer.publicKey.x963Representation,
                    trustedReceiptIssuerSHA256:issuerSHA,grantIssuerSHA256:issuerSHA,sender:first,clock:{ start })
        }
        print("PASS: actual Swift signed ready/reserve receipts, binding-only final OIDC and one-shot transport")
    }
}
