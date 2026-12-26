import Foundation

// For staging builds, change this single value to the HTTPS URL of a test Worker
// bound to its own D1 database. Production builds keep p2p-admin.online.
enum P2PServerConfig {
    static let origin = URL(string: "https://p2p-admin.online")!
}
