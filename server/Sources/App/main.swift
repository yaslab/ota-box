let config = AppConfig.load()
let app = try await buildApplication(config: config)
try await app.runService()
