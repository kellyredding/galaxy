import Foundation

/// Stands in for the app's GalaxyLog, whose file is galaxy.log: the listener's
/// lines go to whatever sink the smoke sets, and nowhere else.
enum GalaxyLog {
    static var sink: (String) -> Void = { _ in }

    static func socket(_ message: String) {
        sink("[Galaxy/socket] \(message)")
    }

    static func request(_ message: String) {
        sink("[Galaxy/request] \(message)")
    }
}
