import Foundation
import Hummingbird

struct HealthResponse: ResponseCodable {
    let status: String
}

/// Builds the application with all routes registered.
/// Kept separate from `main.swift` so tests can construct the same application.
func buildApplication() -> some ApplicationProtocol {
    let router = Router()
    router.get("healthz") { _, _ in
        HealthResponse(status: "ok")
    }

    let environment = ProcessInfo.processInfo.environment
    let hostname = environment["HOST"] ?? "0.0.0.0"
    let port = Int(environment["PORT"] ?? "8080") ?? 8080

    return Application(
        router: router,
        configuration: .init(address: .hostname(hostname, port: port))
    )
}
