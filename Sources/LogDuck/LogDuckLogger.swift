/// Where the client sends its warnings. `print` is the default.
public protocol LogDuckLogger: Sendable {
    func warn(_ message: String)
}

/// The default logger.
public struct PrintLogger: LogDuckLogger {
    public init() {}
    public func warn(_ message: String) {
        print("[LogDuck] \(message)")
    }
}
