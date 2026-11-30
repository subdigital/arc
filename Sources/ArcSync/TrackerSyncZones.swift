import Foundation

/// CloudKit environment names and zone naming shared by every Arc client.
package enum TrackerSyncZones {
    /// The environment recorded in Development bindings.
    package static let developmentEnvironment = "Development"

    /// Prefix of the private zones that hold Production trackers.
    package static let productionPrefix = "ArcTrackerProduction-"

    /// The private zone that holds the Production tracker with `trackerID`.
    package static func production(for trackerID: UUID) -> String { productionPrefix + trackerID.uuidString }
}
