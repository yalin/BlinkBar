import Foundation

public struct Camera: Equatable, Sendable, Identifiable {
    /// Names are not unique, so a camera is always identified by this value.
    public struct ID: Codable, Hashable, Sendable {
        public let kind: Kind
        public let networkID: Int
        public let cameraID: Int
    }

    /// Selects the API family. Newer Mini models are "owls" as well.
    public enum Kind: String, Codable, Sendable {
        case standard
        case mini
        case doorbell
    }

    public let id: ID
    public let name: String
    public let model: String
    public let isOnline: Bool
    let serial: String
    /// Path of the last still image on Blink's servers.
    public internal(set) var thumbnailPath: String?
}

/// The part of the home screen response that lists devices.
struct HomeScreen: Decodable {
    let cameras: [Camera]

    private enum Keys: String, CodingKey { case cameras, owls, doorbells }

    private struct Device: Decodable {
        let id: Int
        let network_id: Int
        let name: String?
        let type: String?
        let status: String?
        let serial: String?
        let thumbnail: String?
    }

    /// Skips a malformed device instead of losing the whole list.
    private struct Lossy: Decodable {
        let device: Device?
        init(from decoder: any Decoder) { device = try? Device(from: decoder) }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        func devices(_ key: Keys, _ kind: Camera.Kind) throws -> [Camera] {
            try (container.decodeIfPresent([Lossy].self, forKey: key) ?? [])
                .compactMap(\.device)
                .map {
                    Camera(
                        id: .init(kind: kind, networkID: $0.network_id, cameraID: $0.id),
                        name: $0.name ?? "Camera",
                        model: $0.type ?? "unknown",
                        // Battery cameras report "done" when they are reachable.
                        isOnline: $0.status == "online" || $0.status == "done",
                        serial: $0.serial ?? "",
                        thumbnailPath: $0.thumbnail
                    )
                }
        }
        cameras =
            try devices(.cameras, .standard) + devices(.owls, .mini) + devices(.doorbells, .doorbell)
    }
}
