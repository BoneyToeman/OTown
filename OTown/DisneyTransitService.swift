import Foundation
import CoreLocation
import Combine
import SwiftUI

// MARK: - Disney World Transit Models

enum DisneyTransitMode: String, CaseIterable, Identifiable, Hashable {
    case monorail = "Monorail"
    case skyliner = "Disney Skyliner"
    case watercraft = "Watercraft"
    case bus = "Disney Bus"
    case walk = "Walk"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .monorail: return "tram.fill"
        case .skyliner: return "cablecar.fill"
        case .watercraft: return "ferry.fill"
        case .bus: return "bus.fill"
        case .walk: return "figure.walk"
        }
    }

    var color: Color {
        switch self {
        case .monorail: return .indigo
        case .skyliner: return Color(red: 0.98, green: 0.72, blue: 0.08) // Bright gold (high contrast over water)
        case .watercraft: return Color(red: 0.86, green: 0.18, blue: 0.46) // Vibrant rose-berry (high contrast over water)
        case .bus: return .blue
        case .walk: return .orange
        }
    }

    var frequencyLabel: String {
        switch self {
        case .monorail: return "Every 5–8 min"
        case .skyliner: return "Continuous"
        case .watercraft: return "Every 15–20 min"
        case .bus: return "Every 15–20 min"
        case .walk: return "Anytime"
        }
    }
}

enum DisneyLocationCategory: String, Hashable {
    case park = "Theme Parks"
    case hub = "Disney Springs & Hubs"
    case resort = "Disney Resorts"
}

struct DisneyPlace: Identifiable, Hashable {
    let id: String
    let name: String
    let shortName: String
    let category: DisneyLocationCategory
    let latitude: Double
    let longitude: Double
    let availableModes: [DisneyTransitMode]
    let scheduleMatchName: String?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct DisneyTransitLeg: Identifiable, Hashable {
    let id: String
    let mode: DisneyTransitMode
    let lineName: String
    let fromId: String
    let toId: String
    let fromName: String
    let toName: String
    let fromCoordinate: CLLocationCoordinate2D
    let toCoordinate: CLLocationCoordinate2D
    let estimatedMinutes: Int
    let frequencyText: String
    let notes: String?

    static func == (lhs: DisneyTransitLeg, rhs: DisneyTransitLeg) -> Bool {
        lhs.id == rhs.id &&
        lhs.mode == rhs.mode &&
        lhs.lineName == rhs.lineName &&
        lhs.fromId == rhs.fromId &&
        lhs.toId == rhs.toId
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(mode)
        hasher.combine(lineName)
        hasher.combine(fromId)
        hasher.combine(toId)
    }
}

struct DisneyRouteSuggestion: Identifiable, Hashable {
    let id: String
    let title: String
    let primaryMode: DisneyTransitMode
    let legs: [DisneyTransitLeg]
    let totalMinutes: Int
    let isRecommended: Bool
    let operatingStatusText: String
    let isOperatingNow: Bool
}

struct DisneyParkScheduleInfo: Identifiable, Hashable {
    let id: String
    let parkName: String
    let openingTime: Date?
    let closingTime: Date?
    let earliestOpen: Date?
    let latestClose: Date?
    let isOpenNow: Bool
    let hoursSummary: String
}

struct DisneyMapLine: Identifiable {
    let id: String
    let name: String
    let mode: DisneyTransitMode
    let coordinates: [CLLocationCoordinate2D]
}

struct DisneyBusRouteOption: Identifiable, Hashable {
    let id: String
    let fromPlace: DisneyPlace
    let toPlace: DisneyPlace
    let lineName: String
    let estimatedMinutes: Int
    let notes: String?

    var title: String {
        "\(fromPlace.shortName) ↔ \(toPlace.shortName)"
    }
}

struct CombinedDisneyOption: Identifiable, Hashable {
    let id: String
    let lynxOption: SingleRouteOption
    let boardingStop: BusStop
    let transferStop: BusStop
    let transferHub: DisneyPlace
    let destinationPlace: DisneyPlace
    let disneyRoute: DisneyRouteSuggestion
    let lynxRideMinutes: Int
    let transferWalkMinutes: Int
    let walkToBoardingMinutes: Int
    let totalMinutes: Int
}

// MARK: - Disney Transit Service (Graph + Live Park Schedules)

@MainActor
final class DisneyTransitService: ObservableObject {
    static let shared = DisneyTransitService()

    @Published private(set) var parkSchedules: [DisneyParkScheduleInfo] = []
    @Published private(set) var lastScheduleRefresh: Date?
    @Published private(set) var isRefreshingSchedules = false

    private var activeScheduleTask: Task<Void, Never>?
    private let session: URLSession

    private static let wdwCenter = CLLocationCoordinate2D(latitude: 28.3852, longitude: -81.5639)

    private nonisolated static let knownWDWParkIds: [(name: String, id: String)] = [
        ("Magic Kingdom Park", "75ea578a-adc8-4116-a54d-dccb60765ef9"),
        ("EPCOT", "47f90d2c-e191-4239-a466-5892ef59a88b"),
        ("Disney's Hollywood Studios", "288747d1-8b4f-4a64-867e-ea7c9b27bad8"),
        ("Disney's Animal Kingdom Theme Park", "1c84a229-8862-4648-9c71-378ddd2c7693")
    ]

    private init() {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: config)
    }

    // MARK: - Walt Disney World Locations

    let places: [DisneyPlace] = [
        // Theme Parks
        DisneyPlace(
            id: "mk",
            name: "Magic Kingdom Park",
            shortName: "Magic Kingdom",
            category: .park,
            latitude: 28.4177,
            longitude: -81.5812,
            availableModes: [.monorail, .watercraft, .bus, .walk],
            scheduleMatchName: "Magic Kingdom"
        ),
        DisneyPlace(
            id: "epcot",
            name: "EPCOT",
            shortName: "EPCOT",
            category: .park,
            latitude: 28.3747,
            longitude: -81.5494,
            availableModes: [.monorail, .skyliner, .watercraft, .bus, .walk],
            scheduleMatchName: "EPCOT"
        ),
        DisneyPlace(
            id: "hs",
            name: "Disney's Hollywood Studios",
            shortName: "Hollywood Studios",
            category: .park,
            latitude: 28.3575,
            longitude: -81.5583,
            availableModes: [.skyliner, .watercraft, .bus, .walk],
            scheduleMatchName: "Hollywood Studios"
        ),
        DisneyPlace(
            id: "ak",
            name: "Disney's Animal Kingdom",
            shortName: "Animal Kingdom",
            category: .park,
            latitude: 28.3553,
            longitude: -81.5901,
            availableModes: [.bus],
            scheduleMatchName: "Animal Kingdom"
        ),

        // Hubs & Dining
        DisneyPlace(
            id: "ds",
            name: "Disney Springs",
            shortName: "Disney Springs",
            category: .hub,
            latitude: 28.3708,
            longitude: -81.5194,
            availableModes: [.watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "ttc",
            name: "Transportation & Ticket Center",
            shortName: "TTC",
            category: .hub,
            latitude: 28.4066,
            longitude: -81.5789,
            availableModes: [.monorail, .watercraft, .walk],
            scheduleMatchName: "Magic Kingdom"
        ),

        // Monorail & Magic Kingdom Resorts
        DisneyPlace(
            id: "contemporary",
            name: "Disney's Contemporary Resort",
            shortName: "Contemporary",
            category: .resort,
            latitude: 28.4153,
            longitude: -81.5743,
            availableModes: [.monorail, .watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "polynesian",
            name: "Disney's Polynesian Village Resort",
            shortName: "Polynesian",
            category: .resort,
            latitude: 28.4055,
            longitude: -81.5844,
            availableModes: [.monorail, .watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "grand_floridian",
            name: "Disney's Grand Floridian Resort",
            shortName: "Grand Floridian",
            category: .resort,
            latitude: 28.4112,
            longitude: -81.5869,
            availableModes: [.monorail, .watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "wilderness_lodge",
            name: "Disney's Wilderness Lodge",
            shortName: "Wilderness Lodge",
            category: .resort,
            latitude: 28.4094,
            longitude: -81.5729,
            availableModes: [.watercraft, .bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "fort_wilderness",
            name: "Disney's Fort Wilderness Resort",
            shortName: "Fort Wilderness",
            category: .resort,
            latitude: 28.4106,
            longitude: -81.5589,
            availableModes: [.watercraft, .bus],
            scheduleMatchName: nil
        ),

        // Skyliner Resorts
        DisneyPlace(
            id: "caribbean_beach",
            name: "Disney's Caribbean Beach Resort",
            shortName: "Caribbean Beach",
            category: .resort,
            latitude: 28.3647,
            longitude: -81.5419,
            availableModes: [.skyliner, .bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "riviera",
            name: "Disney's Riviera Resort",
            shortName: "Riviera",
            category: .resort,
            latitude: 28.3684,
            longitude: -81.5441,
            availableModes: [.skyliner, .bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "pop_century",
            name: "Disney's Pop Century Resort",
            shortName: "Pop Century",
            category: .resort,
            latitude: 28.3502,
            longitude: -81.5435,
            availableModes: [.skyliner, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "art_of_animation",
            name: "Disney's Art of Animation Resort",
            shortName: "Art of Animation",
            category: .resort,
            latitude: 28.3502,
            longitude: -81.5490,
            availableModes: [.skyliner, .bus, .walk],
            scheduleMatchName: nil
        ),

        // EPCOT / BoardWalk Resorts
        DisneyPlace(
            id: "boardwalk",
            name: "Disney's BoardWalk Inn",
            shortName: "BoardWalk",
            category: .resort,
            latitude: 28.3665,
            longitude: -81.5559,
            availableModes: [.watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "yacht_beach",
            name: "Disney's Yacht & Beach Club",
            shortName: "Yacht & Beach Club",
            category: .resort,
            latitude: 28.3714,
            longitude: -81.5574,
            availableModes: [.watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "swan_dolphin",
            name: "Walt Disney World Swan & Dolphin",
            shortName: "Swan & Dolphin",
            category: .resort,
            latitude: 28.3676,
            longitude: -81.5605,
            availableModes: [.watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),

        // Disney Springs Resorts
        DisneyPlace(
            id: "saratoga_springs",
            name: "Disney's Saratoga Springs Resort",
            shortName: "Saratoga Springs",
            category: .resort,
            latitude: 28.3756,
            longitude: -81.5186,
            availableModes: [.watercraft, .bus, .walk],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "old_key_west",
            name: "Disney's Old Key West Resort",
            shortName: "Old Key West",
            category: .resort,
            latitude: 28.3746,
            longitude: -81.5349,
            availableModes: [.watercraft, .bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "port_orleans_fq",
            name: "Disney's Port Orleans – French Quarter",
            shortName: "Port Orleans FQ",
            category: .resort,
            latitude: 28.3810,
            longitude: -81.5370,
            availableModes: [.watercraft, .bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "port_orleans_rs",
            name: "Disney's Port Orleans – Riverside",
            shortName: "Port Orleans RS",
            category: .resort,
            latitude: 28.3858,
            longitude: -81.5377,
            availableModes: [.watercraft, .bus],
            scheduleMatchName: nil
        ),

        // Animal Kingdom & All-Star Resorts
        DisneyPlace(
            id: "ak_lodge",
            name: "Disney's Animal Kingdom Lodge",
            shortName: "Animal Kingdom Lodge",
            category: .resort,
            latitude: 28.3536,
            longitude: -81.6027,
            availableModes: [.bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "coronado_springs",
            name: "Disney's Coronado Springs Resort",
            shortName: "Coronado Springs",
            category: .resort,
            latitude: 28.3627,
            longitude: -81.5754,
            availableModes: [.bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "all_star_sports",
            name: "Disney's All-Star Sports Resort",
            shortName: "All-Star Sports",
            category: .resort,
            latitude: 28.3422,
            longitude: -81.5735,
            availableModes: [.bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "all_star_music",
            name: "Disney's All-Star Music Resort",
            shortName: "All-Star Music",
            category: .resort,
            latitude: 28.3389,
            longitude: -81.5730,
            availableModes: [.bus],
            scheduleMatchName: nil
        ),
        DisneyPlace(
            id: "all_star_movies",
            name: "Disney's All-Star Movies Resort",
            shortName: "All-Star Movies",
            category: .resort,
            latitude: 28.3356,
            longitude: -81.5732,
            availableModes: [.bus],
            scheduleMatchName: nil
        )
    ]

    private lazy var placesById: [String: DisneyPlace] = {
        Dictionary(uniqueKeysWithValues: places.map { ($0.id, $0) })
    }()

    func place(for id: String) -> DisneyPlace? {
        placesById[id]
    }

    func isInsideWDWResort(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let centerLoc = CLLocation(latitude: Self.wdwCenter.latitude, longitude: Self.wdwCenter.longitude)
        let targetLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return centerLoc.distance(from: targetLoc) <= 10_500
    }

    func nearestPlace(to coordinate: CLLocationCoordinate2D) -> DisneyPlace? {
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return places.min { lhs, rhs in
            let dL = target.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
            let dR = target.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
            return dL < dR
        }
    }

    func matchingPlace(title: String, coordinate: CLLocationCoordinate2D) -> DisneyPlace? {
        guard isInsideWDWResort(coordinate) else { return nil }
        let lower = title.lowercased()
        if lower.contains("magic kingdom") { return place(for: "mk") }
        if lower.contains("epcot") { return place(for: "epcot") }
        if lower.contains("hollywood studios") { return place(for: "hs") }
        if lower.contains("animal kingdom lodge") { return place(for: "ak_lodge") }
        if lower.contains("animal kingdom") { return place(for: "ak") }
        if lower.contains("disney springs") { return place(for: "ds") }
        if lower.contains("ticket and transportation") || lower.contains("transportation and ticket") { return place(for: "ttc") }

        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if let closest = nearestPlace(to: coordinate) {
            let d = target.distance(from: CLLocation(latitude: closest.latitude, longitude: closest.longitude))
            if d <= 1_800 { return closest }
        }
        return nil
    }

    private static let guestTransferHubIds = [
        "ttc",
        "ds",
        "contemporary",
        "riviera",
        "caribbean_beach",
        "saratoga_springs",
        "epcot",
        "hs",
        "ak"
    ]

    func transferConnections(
        for routeStops: [BusStop],
        destination: DisneyPlace
    ) -> [(transferStop: BusStop, hub: DisneyPlace, walkMeters: Double, disneyRoute: DisneyRouteSuggestion)] {
        guard !routeStops.isEmpty else { return [] }
        var connections: [(transferStop: BusStop, hub: DisneyPlace, walkMeters: Double, disneyRoute: DisneyRouteSuggestion)] = []

        for hubId in Self.guestTransferHubIds where hubId != destination.id {
            guard let hub = place(for: hubId) else { continue }
            let hubLoc = CLLocation(latitude: hub.latitude, longitude: hub.longitude)
            guard let nearestStop = routeStops.min(by: {
                hubLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                < hubLoc.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
            }) else {
                continue
            }

            let walkMeters = hubLoc.distance(from: CLLocation(latitude: nearestStop.latitude, longitude: nearestStop.longitude))
            guard walkMeters <= 650 else { continue }

            let disneyOptions = routes(from: hub.id, to: destination.id)
            if let bestDisneyRoute = disneyOptions.first {
                connections.append((nearestStop, hub, walkMeters, bestDisneyRoute))
            }
        }

        return connections.sorted { lhs, rhs in
            let lWalkMin = Int((lhs.walkMeters / (1.35 * 60.0)).rounded())
            let rWalkMin = Int((rhs.walkMeters / (1.35 * 60.0)).rounded())
            return (lhs.disneyRoute.totalMinutes + lWalkMin) < (rhs.disneyRoute.totalMinutes + rWalkMin)
        }
    }

    // MARK: - Map Polylines for Disney Network

    var mapLines: [DisneyMapLine] {
        let epcotIG = CLLocationCoordinate2D(latitude: 28.3688, longitude: -81.5529)
        let skylinerStationPopAoA = CLLocationCoordinate2D(latitude: 28.3502, longitude: -81.5462)
        let skylinerHubCBR = CLLocationCoordinate2D(latitude: 28.3629, longitude: -81.5446)

        func coord(_ id: String) -> CLLocationCoordinate2D {
            place(for: id)?.coordinate ?? Self.wdwCenter
        }

        return [
            DisneyMapLine(
                id: "monorail_resort_loop",
                name: "Resort Monorail",
                mode: .monorail,
                coordinates: [
                    coord("ttc"),
                    coord("polynesian"),
                    coord("grand_floridian"),
                    coord("mk"),
                    coord("contemporary"),
                    coord("ttc")
                ]
            ),
            DisneyMapLine(
                id: "monorail_epcot",
                name: "EPCOT Monorail",
                mode: .monorail,
                coordinates: [
                    coord("ttc"),
                    coord("epcot")
                ]
            ),
            DisneyMapLine(
                id: "skyliner_pop",
                name: "Skyliner (Pop / AoA)",
                mode: .skyliner,
                coordinates: [
                    skylinerStationPopAoA,
                    skylinerHubCBR
                ]
            ),
            DisneyMapLine(
                id: "skyliner_hs",
                name: "Skyliner (Hollywood Studios)",
                mode: .skyliner,
                coordinates: [
                    skylinerHubCBR,
                    coord("hs")
                ]
            ),
            DisneyMapLine(
                id: "skyliner_epcot",
                name: "Skyliner (EPCOT / Riviera)",
                mode: .skyliner,
                coordinates: [
                    skylinerHubCBR,
                    coord("riviera"),
                    epcotIG
                ]
            ),
            DisneyMapLine(
                id: "watercraft_friendship",
                name: "Friendship Boats",
                mode: .watercraft,
                coordinates: [
                    epcotIG,
                    coord("boardwalk"),
                    coord("yacht_beach"),
                    coord("swan_dolphin"),
                    coord("hs")
                ]
            ),
            DisneyMapLine(
                id: "watercraft_sassagoula",
                name: "Sassagoula River Cruise",
                mode: .watercraft,
                coordinates: [
                    coord("port_orleans_rs"),
                    coord("port_orleans_fq"),
                    coord("old_key_west"),
                    coord("saratoga_springs"),
                    coord("ds")
                ]
            ),
            DisneyMapLine(
                id: "watercraft_seven_seas",
                name: "Seven Seas Lagoon Ferry & Launches",
                mode: .watercraft,
                coordinates: [
                    coord("ttc"),
                    coord("polynesian"),
                    coord("grand_floridian"),
                    coord("mk")
                ]
            ),
            DisneyMapLine(
                id: "watercraft_bay_lake",
                name: "Bay Lake Launches",
                mode: .watercraft,
                coordinates: [
                    coord("mk"),
                    coord("wilderness_lodge"),
                    coord("fort_wilderness")
                ]
            )
        ]
    }

    var allDisneyBusRoutes: [DisneyBusRouteOption] {
        let edges = buildTransitEdges().filter { $0.mode == .bus }
        var seenPairs: Set<String> = []
        var result: [DisneyBusRouteOption] = []

        for edge in edges {
            let pairKey = [edge.fromId, edge.toId].sorted().joined(separator: "<->")
            guard !seenPairs.contains(pairKey),
                  let fromPlace = place(for: edge.fromId),
                  let toPlace = place(for: edge.toId) else {
                continue
            }
            seenPairs.insert(pairKey)
            result.append(
                DisneyBusRouteOption(
                    id: pairKey,
                    fromPlace: fromPlace,
                    toPlace: toPlace,
                    lineName: edge.lineName,
                    estimatedMinutes: edge.minutes,
                    notes: edge.notes
                )
            )
        }

        return result.sorted {
            if $0.fromPlace.shortName != $1.fromPlace.shortName {
                return $0.fromPlace.shortName < $1.fromPlace.shortName
            }
            return $0.toPlace.shortName < $1.toPlace.shortName
        }
    }

    func routeSuggestion(
        for busOption: DisneyBusRouteOption,
        near userCoordinate: CLLocationCoordinate2D?,
        at now: Date = Date()
    ) -> DisneyRouteSuggestion {
        let origin: DisneyPlace
        let destination: DisneyPlace
        if let userCoordinate {
            let userLoc = CLLocation(latitude: userCoordinate.latitude, longitude: userCoordinate.longitude)
            let dFrom = userLoc.distance(from: CLLocation(latitude: busOption.fromPlace.latitude, longitude: busOption.fromPlace.longitude))
            let dTo = userLoc.distance(from: CLLocation(latitude: busOption.toPlace.latitude, longitude: busOption.toPlace.longitude))
            if dTo < dFrom {
                origin = busOption.toPlace
                destination = busOption.fromPlace
            } else {
                origin = busOption.fromPlace
                destination = busOption.toPlace
            }
        } else {
            origin = busOption.fromPlace
            destination = busOption.toPlace
        }

        let leg = DisneyTransitLeg(
            id: "\(origin.id)->\(destination.id)-\(busOption.lineName)",
            mode: .bus,
            lineName: busOption.lineName,
            fromId: origin.id,
            toId: destination.id,
            fromName: origin.shortName,
            toName: destination.shortName,
            fromCoordinate: origin.coordinate,
            toCoordinate: destination.coordinate,
            estimatedMinutes: busOption.estimatedMinutes,
            frequencyText: DisneyTransitMode.bus.frequencyLabel,
            notes: busOption.notes
        )
        let status = operatingStatus(for: [leg], origin: origin, destination: destination, at: now)
        return DisneyRouteSuggestion(
            id: "bus-\(origin.id)-\(destination.id)",
            title: "\(busOption.lineName): \(origin.shortName) → \(destination.shortName)",
            primaryMode: .bus,
            legs: [leg],
            totalMinutes: busOption.estimatedMinutes,
            isRecommended: true,
            operatingStatusText: status.text,
            isOperatingNow: status.isOperating
        )
    }

    // MARK: - Transit Routing Graph

    private struct GraphEdge {
        let fromId: String
        let toId: String
        let mode: DisneyTransitMode
        let lineName: String
        let minutes: Int
        let notes: String?
    }

    private func buildTransitEdges() -> [GraphEdge] {
        var edges: [GraphEdge] = []

        func addBi(_ a: String, _ b: String, mode: DisneyTransitMode, line: String, minutes: Int, notes: String? = nil) {
            edges.append(GraphEdge(fromId: a, toId: b, mode: mode, lineName: line, minutes: minutes, notes: notes))
            edges.append(GraphEdge(fromId: b, toId: a, mode: mode, lineName: line, minutes: minutes, notes: notes))
        }

        // Express Monorail
        addBi("ttc", "mk", mode: .monorail, line: "Express Monorail", minutes: 5)

        // Resort Monorail Loop (clockwise: TTC -> Poly -> GF -> MK -> Contemp -> TTC)
        let resortLoop = ["ttc", "polynesian", "grand_floridian", "mk", "contemporary"]
        for i in resortLoop.indices {
            let from = resortLoop[i]
            let to = resortLoop[(i + 1) % resortLoop.count]
            edges.append(GraphEdge(fromId: from, toId: to, mode: .monorail, lineName: "Resort Monorail", minutes: 4, notes: "Stops at Magic Kingdom area resorts"))
        }

        // EPCOT Monorail
        addBi("ttc", "epcot", mode: .monorail, line: "EPCOT Monorail", minutes: 11, notes: "Connects EPCOT with TTC")

        // Disney Skyliner
        addBi("pop_century", "caribbean_beach", mode: .skyliner, line: "Disney Skyliner", minutes: 6, notes: "Board between Pop Century & Art of Animation")
        addBi("art_of_animation", "caribbean_beach", mode: .skyliner, line: "Disney Skyliner", minutes: 6, notes: "Board between Pop Century & Art of Animation")
        addBi("caribbean_beach", "hs", mode: .skyliner, line: "Disney Skyliner", minutes: 6, notes: "Direct aerial gondola to Hollywood Studios")
        addBi("caribbean_beach", "riviera", mode: .skyliner, line: "Disney Skyliner", minutes: 4)
        addBi("riviera", "epcot", mode: .skyliner, line: "Disney Skyliner", minutes: 8, notes: "Arrives at EPCOT International Gateway")

        // Watercraft
        addBi("ttc", "mk", mode: .watercraft, line: "Seven Seas Lagoon Ferry", minutes: 10)
        addBi("grand_floridian", "mk", mode: .watercraft, line: "Seven Seas Launch", minutes: 7)
        addBi("polynesian", "mk", mode: .watercraft, line: "Seven Seas Launch", minutes: 9)
        addBi("wilderness_lodge", "mk", mode: .watercraft, line: "Bay Lake Launch", minutes: 10)
        addBi("fort_wilderness", "mk", mode: .watercraft, line: "Bay Lake Launch", minutes: 13)
        addBi("epcot", "boardwalk", mode: .watercraft, line: "Friendship Boat", minutes: 6, notes: "EPCOT International Gateway dock")
        addBi("boardwalk", "yacht_beach", mode: .watercraft, line: "Friendship Boat", minutes: 5)
        addBi("yacht_beach", "swan_dolphin", mode: .watercraft, line: "Friendship Boat", minutes: 5)
        addBi("swan_dolphin", "hs", mode: .watercraft, line: "Friendship Boat", minutes: 8)
        addBi("saratoga_springs", "ds", mode: .watercraft, line: "Sassagoula River Cruise", minutes: 10)
        addBi("old_key_west", "ds", mode: .watercraft, line: "Sassagoula River Cruise", minutes: 15)
        addBi("port_orleans_fq", "ds", mode: .watercraft, line: "Sassagoula River Cruise", minutes: 18)
        addBi("port_orleans_rs", "ds", mode: .watercraft, line: "Sassagoula River Cruise", minutes: 22)

        // Walking Paths
        addBi("contemporary", "mk", mode: .walk, line: "Walking Path", minutes: 8)
        addBi("grand_floridian", "mk", mode: .walk, line: "Walking Path", minutes: 15)
        addBi("polynesian", "ttc", mode: .walk, line: "Walking Path", minutes: 7)
        addBi("polynesian", "grand_floridian", mode: .walk, line: "Walking Path", minutes: 10)
        addBi("pop_century", "art_of_animation", mode: .walk, line: "Generation Gap Bridge", minutes: 4)
        addBi("epcot", "yacht_beach", mode: .walk, line: "Crescent Lake Walkway", minutes: 6)
        addBi("epcot", "boardwalk", mode: .walk, line: "Crescent Lake Walkway", minutes: 7)
        addBi("yacht_beach", "boardwalk", mode: .walk, line: "Crescent Lake Walkway", minutes: 5)
        addBi("boardwalk", "swan_dolphin", mode: .walk, line: "Crescent Lake Walkway", minutes: 6)
        addBi("yacht_beach", "swan_dolphin", mode: .walk, line: "Crescent Lake Walkway", minutes: 6)
        addBi("boardwalk", "hs", mode: .walk, line: "BoardWalk Canal Path", minutes: 15)
        addBi("swan_dolphin", "hs", mode: .walk, line: "BoardWalk Canal Path", minutes: 14)
        addBi("saratoga_springs", "ds", mode: .walk, line: "Disney Springs Walkway", minutes: 10)

        // Direct Disney Resort Buses
        let allResorts = places.filter { $0.category == .resort }.map(\.id)
        let monorailResorts: Set<String> = ["contemporary", "polynesian", "grand_floridian"]
        let skylinerResorts: Set<String> = ["caribbean_beach", "riviera", "pop_century", "art_of_animation"]
        let epcotWalkResorts: Set<String> = ["boardwalk", "yacht_beach", "swan_dolphin"]

        for resort in allResorts {
            // Every resort has Disney Bus service to Disney Springs
            addBi(resort, "ds", mode: .bus, line: "Disney Springs Bus", minutes: 18)

            // Animal Kingdom is served by Disney Bus from every resort
            addBi(resort, "ak", mode: .bus, line: "Disney Resort Bus", minutes: 18)

            // Magic Kingdom: Monorail/Boat resorts use Monorail/Boat/Walk instead of buses
            if !monorailResorts.contains(resort) {
                addBi(resort, "mk", mode: .bus, line: "Disney Resort Bus", minutes: 18, notes: "Drops directly at Magic Kingdom bus loop")
            }

            // EPCOT: Monorail, Skyliner, and Crescent Lake resorts use Monorail/Skyliner/Walk/Boat primarily
            if !monorailResorts.contains(resort) && !skylinerResorts.contains(resort) && !epcotWalkResorts.contains(resort) {
                addBi(resort, "epcot", mode: .bus, line: "Disney Resort Bus", minutes: 16)
            }

            // Hollywood Studios: Skyliner & Crescent Lake resorts use Skyliner/Boat/Walk primarily
            if !skylinerResorts.contains(resort) && !epcotWalkResorts.contains(resort) {
                addBi(resort, "hs", mode: .bus, line: "Disney Resort Bus", minutes: 16)
            }
        }

        // Park-to-Park Disney Buses (where Monorail/Skyliner aren't direct)
        addBi("mk", "hs", mode: .bus, line: "Park-to-Park Bus", minutes: 18, notes: "Boards at TTC/MK bus area depending on park transfer")
        addBi("ttc", "hs", mode: .bus, line: "Park-to-Park Bus", minutes: 16)
        addBi("mk", "ak", mode: .bus, line: "Park-to-Park Bus", minutes: 20)
        addBi("ttc", "ak", mode: .bus, line: "Park-to-Park Bus", minutes: 18)
        addBi("epcot", "ak", mode: .bus, line: "Park-to-Park Bus", minutes: 16)
        addBi("hs", "ak", mode: .bus, line: "Park-to-Park Bus", minutes: 14)

        return edges
    }

    func routes(from fromId: String, to toId: String, at now: Date = Date()) -> [DisneyRouteSuggestion] {
        guard fromId != toId, let startPlace = place(for: fromId), let endPlace = place(for: toId) else {
            return []
        }

        let edges = buildTransitEdges()
        var adjacency: [String: [GraphEdge]] = [:]
        for edge in edges {
            adjacency[edge.fromId, default: []].append(edge)
        }

        // BFS / DFS up to 3 hops to find diverse route paths without loops
        struct SearchState {
            let currentId: String
            let edges: [GraphEdge]
            let totalMinutes: Int
            let visited: Set<String>
        }

        var queue: [SearchState] = [SearchState(currentId: fromId, edges: [], totalMinutes: 0, visited: [fromId])]
        var rawPaths: [[GraphEdge]] = []

        while !queue.isEmpty {
            let state = queue.removeFirst()
            if state.edges.count >= 3 { continue }

            for edge in adjacency[state.currentId] ?? [] {
                if state.visited.contains(edge.toId) { continue }
                let nextEdges = state.edges + [edge]
                let nextMinutes = state.totalMinutes + edge.minutes

                if edge.toId == toId {
                    rawPaths.append(nextEdges)
                    continue
                }

                // Only continue if <= 2 hops so far
                if nextEdges.count < 3 {
                    var nextVisited = state.visited
                    nextVisited.insert(edge.toId)
                    queue.append(SearchState(
                        currentId: edge.toId,
                        edges: nextEdges,
                        totalMinutes: nextMinutes,
                        visited: nextVisited
                    ))
                }
            }
        }

        // Collapse consecutive edges on the exact same line & mode into a single leg
        func compress(_ path: [GraphEdge]) -> [DisneyTransitLeg] {
            var legs: [DisneyTransitLeg] = []
            for edge in path {
                if let last = legs.last,
                   last.mode == edge.mode,
                   last.lineName == edge.lineName {
                    let merged = DisneyTransitLeg(
                        id: "\(last.fromId)->\(edge.toId)-\(last.lineName)",
                        mode: last.mode,
                        lineName: last.lineName,
                        fromId: last.fromId,
                        toId: edge.toId,
                        fromName: last.fromName,
                        toName: place(for: edge.toId)?.shortName ?? edge.toId,
                        fromCoordinate: last.fromCoordinate,
                        toCoordinate: place(for: edge.toId)?.coordinate ?? Self.wdwCenter,
                        estimatedMinutes: last.estimatedMinutes + edge.minutes,
                        frequencyText: last.frequencyText,
                        notes: last.notes ?? edge.notes
                    )
                    legs[legs.count - 1] = merged
                } else {
                    let fromPlace = place(for: edge.fromId)
                    let toPlace = place(for: edge.toId)
                    legs.append(
                        DisneyTransitLeg(
                            id: "\(edge.fromId)->\(edge.toId)-\(edge.lineName)",
                            mode: edge.mode,
                            lineName: edge.lineName,
                            fromId: edge.fromId,
                            toId: edge.toId,
                            fromName: fromPlace?.shortName ?? edge.fromId,
                            toName: toPlace?.shortName ?? edge.toId,
                            fromCoordinate: fromPlace?.coordinate ?? Self.wdwCenter,
                            toCoordinate: toPlace?.coordinate ?? Self.wdwCenter,
                            estimatedMinutes: edge.minutes,
                            frequencyText: edge.mode.frequencyLabel,
                            notes: edge.notes
                        )
                    )
                }
            }
            return legs
        }

        // Deduplicate by mode/line signature, keeping fastest path per signature
        var bestBySignature: [String: [DisneyTransitLeg]] = [:]
        for path in rawPaths {
            let legs = compress(path)
            guard legs.count <= 2 else { continue }
            let signature = legs.map { "\($0.mode.rawValue):\($0.lineName)" }.joined(separator: " -> ")
            let total = totalDuration(for: legs)
            if let existing = bestBySignature[signature] {
                if total < totalDuration(for: existing) {
                    bestBySignature[signature] = legs
                }
            } else {
                bestBySignature[signature] = legs
            }
        }

        let sortedCandidates = bestBySignature.values.sorted { lhs, rhs in
            let scoreL = scoreRoute(lhs)
            let scoreR = scoreRoute(rhs)
            if scoreL != scoreR { return scoreL < scoreR }
            return totalDuration(for: lhs) < totalDuration(for: rhs)
        }

        let topCandidates = Array(sortedCandidates.prefix(4))
        return topCandidates.enumerated().map { index, legs in
            let primaryMode = legs.first(where: { $0.mode != .walk })?.mode ?? .walk
            let title: String
            if legs.count == 1 {
                title = legs[0].lineName
            } else {
                title = legs.map(\.lineName).joined(separator: " → ")
            }
            let status = operatingStatus(for: legs, origin: startPlace, destination: endPlace, at: now)
            return DisneyRouteSuggestion(
                id: "\(fromId)-\(toId)-\(index)-\(title)",
                title: title,
                primaryMode: primaryMode,
                legs: legs,
                totalMinutes: totalDuration(for: legs),
                isRecommended: index == 0,
                operatingStatusText: status.text,
                isOperatingNow: status.isOperating
            )
        }
    }

    private func totalDuration(for legs: [DisneyTransitLeg]) -> Int {
        let travel = legs.reduce(0) { $0 + $1.estimatedMinutes }
        let transferWait = max(0, legs.count - 1) * 5
        return travel + transferWait
    }

    private func scoreRoute(_ legs: [DisneyTransitLeg]) -> Int {
        // Prefer fewer transfers, continuous/rail/skyliner over buses when comparable, and shorter total duration
        let transferPenalty = max(0, legs.count - 1) * 8
        let modeBonus: Int = {
            if legs.allSatisfy({ $0.mode == .skyliner || $0.mode == .monorail || $0.mode == .walk }) {
                return -4
            }
            return 0
        }()
        return totalDuration(for: legs) + transferPenalty + modeBonus
    }

    private func operatingStatus(
        for legs: [DisneyTransitLeg],
        origin: DisneyPlace,
        destination: DisneyPlace,
        at now: Date
    ) -> (isOperating: Bool, text: String) {
        if legs.allSatisfy({ $0.mode == .walk }) {
            return (true, "Walkable anytime")
        }

        let connectedParkMatches = [origin.scheduleMatchName, destination.scheduleMatchName].compactMap { $0 }
        if !connectedParkMatches.isEmpty, !parkSchedules.isEmpty {
            let matching = parkSchedules.filter { info in
                connectedParkMatches.contains { info.parkName.localizedCaseInsensitiveContains($0) }
            }
            if !matching.isEmpty {
                let anyOpenWindow = matching.contains { info in
                    guard let open = info.earliestOpen, let close = info.latestClose else {
                        return info.isOpenNow
                    }
                    // Disney transit operates ~45 min before earliest open until ~90 min after park close
                    let transitStart = open.addingTimeInterval(-45 * 60)
                    let transitEnd = close.addingTimeInterval(90 * 60)
                    return now >= transitStart && now <= transitEnd
                }
                if let sample = matching.first {
                    if anyOpenWindow {
                        return (true, "Operating today (\(sample.hoursSummary))")
                    } else {
                        return (false, "Outside park transit window (\(sample.hoursSummary))")
                    }
                }
            }
        }

        // Disney Springs / general resort transit window (~8:00 AM - 11:30 PM Eastern)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let hour = cal.component(.hour, from: now)
        let minute = cal.component(.minute, from: now)
        let minsOfDay = hour * 60 + minute
        if minsOfDay >= 7 * 60 && minsOfDay <= 23 * 60 + 30 {
            return (true, "Typical service: ~7:00 AM – 11:30 PM")
        }
        return (false, "Late-night hours (limited/after service)")
    }

    // MARK: - ThemeParks.wiki Live Operating Schedules

    func refreshLiveSchedulesIfNeeded(force: Bool = false) async {
        if let existing = activeScheduleTask {
            await existing.value
            return
        }
        if !force, let last = lastScheduleRefresh, Date().timeIntervalSince(last) < 2 * 3600, !parkSchedules.isEmpty {
            return
        }

        isRefreshingSchedules = true
        let task = Task { @MainActor in
            defer { self.isRefreshingSchedules = false }
            let fetched = await Self.fetchWDWScheduleSnapshot(session: self.session)
            if !fetched.isEmpty {
                self.parkSchedules = fetched
                self.lastScheduleRefresh = Date()
            }
        }

        activeScheduleTask = task
        await task.value
        activeScheduleTask = nil
    }

    private nonisolated static func fetchWDWScheduleSnapshot(session: URLSession) async -> [DisneyParkScheduleInfo] {
        let parkTargets = await resolveWDWParkIds(session: session)
        let easternTZ = TimeZone(identifier: "America/New_York") ?? .current
        var easternCal = Calendar(identifier: .gregorian)
        easternCal.timeZone = easternTZ

        let todayString: String = {
            let fmt = DateFormatter()
            fmt.calendar = easternCal
            fmt.timeZone = easternTZ
            fmt.dateFormat = "yyyy-MM-dd"
            return fmt.string(from: Date())
        }()

        let timeFormatter = DateFormatter()
        timeFormatter.calendar = easternCal
        timeFormatter.timeZone = easternTZ
        timeFormatter.timeStyle = .short

        let isoWithFraction = ISO8601DateFormatter()
        isoWithFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        func parseISODate(_ raw: String?) -> Date? {
            guard let raw else { return nil }
            return isoWithFraction.date(from: raw) ?? isoStandard.date(from: raw)
        }

        var results: [DisneyParkScheduleInfo] = []
        let now = Date()

        for target in parkTargets {
            guard let url = URL(string: "https://api.themeparks.wiki/v1/entity/\(target.id)/schedule") else { continue }
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode(ThemeParksScheduleResponse.self, from: data) else {
                continue
            }

            let todayEntries = decoded.schedule.filter { $0.date == todayString }
            let operatingEntry = todayEntries.first { $0.type == "OPERATING" }
            let allOpens = todayEntries.compactMap { parseISODate($0.openingTime) }
            let allCloses = todayEntries.compactMap { parseISODate($0.closingTime) }

            let stdOpen = parseISODate(operatingEntry?.openingTime) ?? allOpens.min()
            let stdClose = parseISODate(operatingEntry?.closingTime) ?? allCloses.max()
            let earliestOpen = allOpens.min() ?? stdOpen
            let latestClose = allCloses.max() ?? stdClose

            let isOpenNow: Bool
            if let open = earliestOpen, let close = latestClose {
                isOpenNow = now >= open && now <= close
            } else {
                isOpenNow = false
            }

            let summary: String
            if let open = stdOpen, let close = stdClose {
                summary = "\(timeFormatter.string(from: open)) – \(timeFormatter.string(from: close))"
            } else {
                summary = "Check park hours"
            }

            results.append(
                DisneyParkScheduleInfo(
                    id: target.id,
                    parkName: decoded.name.isEmpty ? target.name : decoded.name,
                    openingTime: stdOpen,
                    closingTime: stdClose,
                    earliestOpen: earliestOpen,
                    latestClose: latestClose,
                    isOpenNow: isOpenNow,
                    hoursSummary: summary
                )
            )
        }

        return results
    }

    private nonisolated static func resolveWDWParkIds(session: URLSession) async -> [(name: String, id: String)] {
        guard let url = URL(string: "https://api.themeparks.wiki/v1/destinations") else {
            return knownWDWParkIds
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(ThemeParksDestinationsResponse.self, from: data),
              let wdw = decoded.destinations.first(where: { $0.name.localizedCaseInsensitiveContains("Walt Disney World") }),
              !wdw.parks.isEmpty else {
            return knownWDWParkIds
        }

        let mainParks = wdw.parks.filter { park in
            let lower = park.name.lowercased()
            return lower.contains("magic kingdom")
                || lower.contains("epcot")
                || lower.contains("hollywood studios")
                || lower.contains("animal kingdom")
        }
        return mainParks.isEmpty ? knownWDWParkIds : mainParks.map { ($0.name, $0.id) }
    }
}

// MARK: - ThemeParks.wiki JSON DTOs

private nonisolated struct ThemeParksDestinationsResponse: Decodable, Sendable {
    nonisolated struct Destination: Decodable, Sendable {
        nonisolated struct Park: Decodable, Sendable {
            let id: String
            let name: String
        }
        let id: String
        let name: String
        let parks: [Park]
    }
    let destinations: [Destination]
}

private nonisolated struct ThemeParksScheduleResponse: Decodable, Sendable {
    nonisolated struct Entry: Decodable, Sendable {
        let date: String
        let openingTime: String?
        let closingTime: String?
        let type: String
    }
    let id: String
    let name: String
    let schedule: [Entry]
}
