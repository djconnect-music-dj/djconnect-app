#if targetEnvironment(simulator) && DJCONNECT_SIMULATED_WIDGET_E2E
import Foundation

/// Compiled only into the isolated qualification copy. The relay event carries
/// no media. The response still goes through the shipping online read decoder.
@MainActor public enum DJConnectSimulatorWidgetAdapter {
    private struct Input: Decodable {
        let run_id: String
        let sequence: Int
        let projection_sequence: Int
        let session_id: String
        let origin: URL
        let authorization: DJConnectOnlineWidgetReadAuthorization
    }

    private static let inputLimit = 4096
    private static let fileName = "DJConnectWidgetSimulatorReceipt.json"
    private static let route = "widget-simulator-invalidate"

    private static func input() -> (URL, Data, Input)? {
        guard let directory = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.dev.djconnect"
        ) else { return nil }
        let url = directory.appendingPathComponent(fileName)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= inputLimit,
              let bytes = try? Data(contentsOf: url), bytes.count == size,
              let value = try? JSONDecoder().decode(Input.self, from: bytes),
              value.run_id.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$", options: .regularExpression) != nil,
              DJConnectSurfacePushCoordinate.identifier(value.session_id),
              value.sequence > 0, value.projection_sequence > 0,
              value.authorization.isValid, value.authorization.registration.platform == "ipados",
              let origin = URLComponents(url: value.origin, resolvingAgainstBaseURL: false),
              origin.scheme == "http", origin.host == "127.0.0.1",
              let port = origin.port, (1024...65535).contains(port),
              origin.path.isEmpty, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil else { return nil }
        return (url, bytes, value)
    }

    public static func acceptsReload(_ signal: URL) -> Bool {
        guard signal.scheme == "djconnect", signal.host == route, signal.path.isEmpty,
              signal.user == nil, signal.password == nil, signal.port == nil,
              signal.fragment == nil, let (_, _, value) = input(),
              let items = URLComponents(url: signal, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        return items == [
            .init(name: "run", value: value.run_id),
            .init(name: "sequence", value: String(value.sequence)),
        ]
    }

    static func read() async -> DJConnectWidgetOnlineRead.Result {
        guard let (inputURL, original, value) = input() else { return .unavailable }
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && (try? Data(contentsOf: inputURL)) == original
        }
        let record = DJConnectWidgetOnlineRead.Record(origin: value.origin, sessionID: value.session_id,
            environment: .sandbox, authorization: value.authorization)
        do {
            let client = try DJConnectSurfaceBackgroundHTTP(baseURL: value.origin)
            let result = try await client.readOnlineWidget(record, isCurrent: current)
            guard current(), case .widget(let cache) = result,
                  cache.projection.schema_version == 4,
                  cache.projection.delivery_sequence == value.projection_sequence else { return .unconfirmed }
            return result
        } catch { return .unconfirmed }
    }
}
#endif
