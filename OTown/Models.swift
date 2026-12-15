import Foundation
import Combine
import CoreLocation
import MapKit
import SwiftUI
import ZIPFoundation

// MARK: - Core Transit Models

struct TransitRoute: Identifiable, Hashable {
    let id: String
    let shortName: String
    let longName: String
    let colorHex: String?
}

struct BusStop: Identifiable, Hashable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct LiveBus: Identifiable, Hashable {
    let id: String
    let routeId: String
    let tripId: String?
    let latitude: Double
    let longitude: Double
    let bearing: Double?
    let label: String?
    let currentStopSequence: Int?
    let currentStopId: String?

    init(
        id: String,
        routeId: String,
        tripId: String?,
        latitude: Double,
        longitude: Double,
        bearing: Double?,
        label: String?,
        currentStopSequence: Int? = nil,
        currentStopId: String? = nil
    ) {
        self.id = id
        self.routeId = routeId
        self.tripId = tripId
        self.latitude = latitude
        self.longitude = longitude
        self.bearing = bearing
        self.label = label
        self.currentStopSequence = currentStopSequence
        self.currentStopId = currentStopId
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct IncomingBusArrival: Identifiable, Hashable {
    let id: String
    let bus: LiveBus
    let distanceMeters: Double
    let delaySeconds: Int?
    let etaSeconds: Int?
    let expectedArrivalText: String?
}

struct SingleRouteOption: Identifiable, Hashable {
    var id: String { routeId }
    let routeId: String
    let routeShortName: String
    let routeLongName: String
    let walkToStopMeters: Double
    let walkFromDropOffMeters: Double
}

struct DestinationPlan: Equatable {
    let title: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: DestinationPlan, rhs: DestinationPlan) -> Bool {
        lhs.title == rhs.title &&
        lhs.subtitle == rhs.subtitle &&
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

struct WalkStepItem: Identifiable, Hashable {
    let id: String
    let instruction: String
    let distanceMeters: Double
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: WalkStepItem, rhs: WalkStepItem) -> Bool {
        lhs.id == rhs.id &&
        lhs.instruction == rhs.instruction &&
        lhs.distanceMeters == rhs.distanceMeters &&
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(instruction)
        hasher.combine(distanceMeters)
        hasher.combine(coordinate.latitude)
        hasher.combine(coordinate.longitude)
    }
}

enum WalkLeg: String, Hashable {
    case boarding
    case dropOff
}

// MARK: - Static & Live-Synced GTFS Store

private struct TripStopEntry: Sendable {
    let sequence: Int
    let stopId: String
    let timeSeconds: Int32
}

private struct ParsedGTFSBundle: Sendable {
    let routes: [TransitRoute]
    let allStops: [BusStop]
    let routesById: [String: TransitRoute]
    let routesByShortName: [String: TransitRoute]
    let stopsById: [String: BusStop]
    let routeStopsMap: [String: [BusStop]]
    let stopRoutesMap: [String: Set<String>]
    let routeShapesMap: [String: [[CLLocationCoordinate2D]]]
    let tripToRouteIdMap: [String: String]
    let routeTripIdsMap: [String: [String]]
    let tripStopEntriesByTripId: [String: [TripStopEntry]]
}

@MainActor
final class TransitStaticStore: ObservableObject {
    static let shared = TransitStaticStore()

    @Published private(set) var gtfsVersion: Int = 0
    @Published private(set) var isRefreshingGTFS: Bool = false

    private(set) var routes: [TransitRoute] = []
    private(set) var allStops: [BusStop] = []
    private(set) var sunRailStops: [BusStop] = []
    private(set) var sunRailShapeCoordinates: [[CLLocationCoordinate2D]] = []

    private var routesById: [String: TransitRoute] = [:]
    private var routesByShortName: [String: TransitRoute] = [:]
    private var stopsById: [String: BusStop] = [:]
    private var routeStopsMap: [String: [BusStop]] = [:]
    private var stopRoutesMap: [String: Set<String>] = [:]
    private var routeShapesMap: [String: [[CLLocationCoordinate2D]]] = [:]
    private var tripToRouteIdMap: [String: String] = [:]
    private var routeTripIdsMap: [String: [String]] = [:]
    private var tripStopEntriesByTripId: [String: [TripStopEntry]] = [:]

    private var activeRefreshTask: Task<Void, Never>?

    private nonisolated static let primaryGTFSZipURL = URL(string: "http://gtfsrt.golynx.com/gtfsrt/google_transit.zip")!
    private nonisolated static let fallbackGTFSZipURL = URL(string: "https://www.golynx.com/lynxmap/GoLYNX_data/google_transit.zip")!
    private nonisolated static let lastCheckedKey = "lynx_gtfs_last_checked_at"
    private nonisolated static let etagKey = "lynx_gtfs_etag"
    private nonisolated static let lastModifiedKey = "lynx_gtfs_last_modified"

    private nonisolated static var liveGTFSDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LiveGTFS", isDirectory: true)
    }

    private init() {
        loadInitialGTFS()
    }

    nonisolated func gtfsFileURL(named name: String, ext: String = "txt") -> URL? {
        let liveURL = Self.liveGTFSDirectory.appendingPathComponent("\(name).\(ext)")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: liveURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > 0 {
            return liveURL
        }
        return Bundle.main.url(forResource: name, withExtension: ext)
    }

    func route(for routeId: String) -> TransitRoute? {
        let trimmed = routeId.trimmingCharacters(in: .whitespacesAndNewlines)
        return routesById[trimmed] ?? routesByShortName[trimmed.uppercased()]
    }

    func stops(for routeId: String) -> [BusStop] {
        routeStopsMap[routeId] ?? []
    }

    func routeIds(for stopId: String) -> Set<String> {
        stopRoutesMap[stopId] ?? []
    }

    func shapes(for routeId: String) -> [[CLLocationCoordinate2D]] {
        routeShapesMap[routeId] ?? []
    }

    func tripRouteId(for tripId: String) -> String? {
        tripToRouteIdMap[tripId]
    }

    func estimatedRideMinutes(routeId: String, fromStop: BusStop, toStop: BusStop) -> Int? {
        let tripIds = routeTripIdsMap[routeId] ?? []
        guard !tripIds.isEmpty else { return nil }

        let exactDurations = scheduledRideDurations(
            tripIds: tripIds,
            startStopIds: [fromStop.id],
            endStopIds: [toStop.id]
        )
        if let median = medianValue(of: exactDurations) {
            return max(2, median)
        }

        let routeStops = stops(for: routeId)
        let startLoc = CLLocation(latitude: fromStop.latitude, longitude: fromStop.longitude)
        let endLoc = CLLocation(latitude: toStop.latitude, longitude: toStop.longitude)

        let nearbyStartIds = Set(
            routeStops
                .filter { startLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <= 160 }
                .map(\.id)
        )
        let nearbyEndIds = Set(
            routeStops
                .filter { endLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <= 160 }
                .map(\.id)
        )

        guard !nearbyStartIds.isEmpty, !nearbyEndIds.isEmpty else { return nil }
        let nearbyDurations = scheduledRideDurations(
            tripIds: tripIds,
            startStopIds: nearbyStartIds,
            endStopIds: nearbyEndIds
        )
        if let median = medianValue(of: nearbyDurations) {
            return max(2, median)
        }
        return nil
    }

    private func scheduledRideDurations(
        tripIds: [String],
        startStopIds: Set<String>,
        endStopIds: Set<String>
    ) -> [Int] {
        var durations: [Int] = []
        durations.reserveCapacity(15)

        for tripId in tripIds {
            guard let entries = tripStopEntriesByTripId[tripId], !entries.isEmpty else { continue }
            guard let startIdx = entries.firstIndex(where: { startStopIds.contains($0.stopId) && $0.timeSeconds >= 0 }),
                  let endIdx = entries[startIdx...].firstIndex(where: { endStopIds.contains($0.stopId) && $0.timeSeconds >= 0 }),
                  startIdx < endIdx else {
                continue
            }

            let deltaSeconds = Int(entries[endIdx].timeSeconds - entries[startIdx].timeSeconds)
            if deltaSeconds > 0 {
                durations.append(max(2, Int((Double(deltaSeconds) / 60.0).rounded())))
                if durations.count >= 15 { break }
            }
        }
        return durations
    }

    private func medianValue(of values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    func upcomingStops(for bus: LiveBus, limit: Int = 5) -> [BusStop] {
        guard limit > 0 else { return [] }
        let busLocation = CLLocation(latitude: bus.latitude, longitude: bus.longitude)

        if let tripId = bus.tripId,
           let entries = tripStopEntriesByTripId[tripId],
           !entries.isEmpty {
            let ordered: [(sequence: Int, stop: BusStop)] = entries.compactMap { entry in
                guard let stop = stopsById[entry.stopId] else { return nil }
                return (entry.sequence, stop)
            }

            if !ordered.isEmpty {
                let startIndex: Int
                if let stopId = bus.currentStopId,
                   let idx = ordered.firstIndex(where: { $0.stop.id == stopId }) {
                    startIndex = idx
                } else if let currentSeq = bus.currentStopSequence,
                          let idx = ordered.firstIndex(where: { $0.sequence >= currentSeq }) {
                    startIndex = idx
                } else {
                    var nearestIdx = 0
                    var minDist = Double.greatestFiniteMagnitude
                    for (idx, item) in ordered.enumerated() {
                        let d = busLocation.distance(from: CLLocation(latitude: item.stop.latitude, longitude: item.stop.longitude))
                        if d < minDist {
                            minDist = d
                            nearestIdx = idx
                        }
                    }

                    if let bearing = bus.bearing, bearing.isFinite,
                       !isStopAhead(item: ordered[nearestIdx].stop, from: bus, bearingDegrees: bearing),
                       nearestIdx + 1 < ordered.count {
                        startIndex = nearestIdx + 1
                    } else {
                        startIndex = nearestIdx
                    }
                }

                return Array(ordered[startIndex...].prefix(limit).map(\.stop))
            }
        }

        let routeStops = stops(for: bus.routeId)
        guard !routeStops.isEmpty else { return [] }

        let candidates: [BusStop]
        if let bearing = bus.bearing, bearing.isFinite {
            let ahead = routeStops.filter { isStopAhead(item: $0, from: bus, bearingDegrees: bearing) }
            candidates = ahead.isEmpty ? routeStops : ahead
        } else {
            candidates = routeStops
        }

        return Array(
            candidates
                .sorted {
                    busLocation.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                    < busLocation.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
                }
                .prefix(limit)
        )
    }

    private func isStopAhead(item stop: BusStop, from bus: LiveBus, bearingDegrees: Double) -> Bool {
        let rad = bearingDegrees * .pi / 180.0
        let headingEast = sin(rad)
        let headingNorth = cos(rad)
        let latScale = cos(bus.latitude * .pi / 180.0)
        let deltaEast = (stop.longitude - bus.longitude) * latScale
        let deltaNorth = stop.latitude - bus.latitude
        return (deltaEast * headingEast + deltaNorth * headingNorth) >= 0
    }

    // MARK: - LYMMO Classification

    func isLymmoRoute(_ routeId: String) -> Bool {
        guard let route = route(for: routeId) else {
            let upper = routeId.uppercased()
            return upper.contains("LYMMO") || ["60", "61", "62", "63"].contains(upper)
        }
        let shortUpper = route.shortName.uppercased()
        let longUpper = route.longName.uppercased()
        return shortUpper.contains("LYMMO")
            || longUpper.contains("LYMMO")
            || ["60", "61", "62", "63"].contains(shortUpper)
    }

    func stopServesLymmo(_ stopId: String) -> Bool {
        routeIds(for: stopId).contains { isLymmoRoute($0) }
    }

    func isLymmoOnlyStop(_ stopId: String) -> Bool {
        let routes = routeIds(for: stopId)
        return !routes.isEmpty && routes.allSatisfy { isLymmoRoute($0) }
    }

    func lymmoLineLabel(for routeId: String) -> String? {
        guard isLymmoRoute(routeId) else { return nil }
        let matched = route(for: routeId)
        let combined = "\(matched?.shortName ?? "") \(matched?.longName ?? "")".uppercased()
        if combined.contains("ORANGE") || combined.contains("60") { return "LYMMO Orange" }
        if combined.contains("LIME") || combined.contains("61") { return "LYMMO Lime" }
        if combined.contains("GRAPEFRUIT") || combined.contains("62") { return "LYMMO Grapefruit" }
        if combined.contains("NORTH") || combined.contains("63") { return "LYMMO North Quarter" }
        return "LYMMO"
    }

    // MARK: - GTFS Bundle Loading & Live Sync

    private func loadInitialGTFS() {
        let liveDir = Self.hasCachedLiveGTFS() ? Self.liveGTFSDirectory : nil
        let parsed = Self.parseGTFS(from: liveDir)
        applyParsedGTFS(parsed)
        parseSunRailFiles()
    }

    private func applyParsedGTFS(_ parsed: ParsedGTFSBundle) {
        routes = parsed.routes
        allStops = parsed.allStops
        routesById = parsed.routesById
        routesByShortName = parsed.routesByShortName
        stopsById = parsed.stopsById
        routeStopsMap = parsed.routeStopsMap
        stopRoutesMap = parsed.stopRoutesMap
        routeShapesMap = parsed.routeShapesMap
        tripToRouteIdMap = parsed.tripToRouteIdMap
        routeTripIdsMap = parsed.routeTripIdsMap
        tripStopEntriesByTripId = parsed.tripStopEntriesByTripId
    }

    func refreshLiveGTFSIfNeeded(force: Bool = false) async {
        if let existingTask = activeRefreshTask {
            await existingTask.value
            return
        }

        let hasCached = Self.hasCachedLiveGTFS()
        let lastChecked = UserDefaults.standard.double(forKey: Self.lastCheckedKey)
        let elapsed = Date().timeIntervalSince1970 - lastChecked
        if hasCached {
            if !force && lastChecked > 0 && elapsed < 6 * 3600 { return }
            if force && lastChecked > 0 && elapsed < 300 { return }
        } else if force && lastChecked > 0 && elapsed < 60 {
            return
        }

        isRefreshingGTFS = true
        let task = Task { @MainActor in
            defer { self.isRefreshingGTFS = false }
            let parsed = await Task.detached(priority: .utility) {
                await Self.downloadAndParseLiveGTFS(hasCached: hasCached)
            }.value

            if let parsed, !parsed.routes.isEmpty {
                self.applyParsedGTFS(parsed)
                self.gtfsVersion += 1
            }
        }

        activeRefreshTask = task
        await task.value
        activeRefreshTask = nil
    }

    private nonisolated static func hasCachedLiveGTFS() -> Bool {
        let fm = FileManager.default
        let routesURL = liveGTFSDirectory.appendingPathComponent("routes.txt")
        let tripsURL = liveGTFSDirectory.appendingPathComponent("trips.txt")
        return fm.fileExists(atPath: routesURL.path) && fm.fileExists(atPath: tripsURL.path)
    }

    private nonisolated static func downloadAndParseLiveGTFS(hasCached: Bool) async -> ParsedGTFSBundle? {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)

        let candidateURLs = [primaryGTFSZipURL, fallbackGTFSZipURL]
        let etag = hasCached ? UserDefaults.standard.string(forKey: etagKey) : nil
        let lastModified = hasCached ? UserDefaults.standard.string(forKey: lastModifiedKey) : nil

        for url in candidateURLs {
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }

                if http.statusCode == 304 {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckedKey)
                    return nil
                }

                guard (200...299).contains(http.statusCode), !data.isEmpty else { continue }

                if let parsed = try extractAndParseGTFSZip(data: data) {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckedKey)
                    if let newEtag = http.value(forHTTPHeaderField: "ETag") {
                        UserDefaults.standard.set(newEtag, forKey: etagKey)
                    }
                    if let newLastMod = http.value(forHTTPHeaderField: "Last-Modified") {
                        UserDefaults.standard.set(newLastMod, forKey: lastModifiedKey)
                    }
                    return parsed
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private nonisolated static func extractAndParseGTFSZip(data: Data) throws -> ParsedGTFSBundle? {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("otown-gtfs-\(UUID().uuidString)", isDirectory: true)
        let zipURL = workDir.appendingPathComponent("google_transit.zip")
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        try data.write(to: zipURL, options: .atomic)
        try fm.unzipItem(at: zipURL, to: extractDir)

        let targetFiles = ["routes.txt", "stops.txt", "trips.txt", "shapes.txt", "stop_times.txt"]
        var foundURLs: [String: URL] = [:]

        if let enumerator = fm.enumerator(at: extractDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent.lowercased()
                if targetFiles.contains(name), foundURLs[name] == nil {
                    foundURLs[name] = fileURL
                }
            }
        }

        guard foundURLs["routes.txt"] != nil, foundURLs["trips.txt"] != nil else {
            return nil
        }

        try fm.createDirectory(at: liveGTFSDirectory, withIntermediateDirectories: true)
        for name in targetFiles {
            guard let sourceURL = foundURLs[name] else { continue }
            let destURL = liveGTFSDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
        }

        let parsed = parseGTFS(from: liveGTFSDirectory)
        return parsed.routes.isEmpty ? nil : parsed
    }

    private nonisolated static func readTextLines(named name: String, ext: String = "txt", preferredDirectory: URL?) -> [String] {
        let preferredURL = preferredDirectory?.appendingPathComponent("\(name).\(ext)")
        let fileURL: URL?
        if let preferredURL, FileManager.default.fileExists(atPath: preferredURL.path) {
            fileURL = preferredURL
        } else {
            fileURL = Bundle.main.url(forResource: name, withExtension: ext)
        }
        guard let url = fileURL,
              let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        return raw.split(whereSeparator: \.isNewline).map(String.init)
    }

    private nonisolated static func splitCSV(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false

        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                fields.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            } else {
                current.append(ch)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return fields
    }

    private nonisolated static func parseGTFS(from directory: URL?) -> ParsedGTFSBundle {
        let (routes, routesById, routesByShortName) = parseRoutes(from: directory)
        let (allStops, stopsById) = parseStops(from: directory)
        let (tripToRouteIdMap, routeTripIdsMap, routeShapesMap) = parseTripsAndShapes(from: directory)
        let (routeStopsMap, stopRoutesMap, tripStopEntriesByTripId) = parseStopTimesToLinkRoutes(
            from: directory,
            tripToRouteIdMap: tripToRouteIdMap,
            stopsById: stopsById
        )

        return ParsedGTFSBundle(
            routes: routes,
            allStops: allStops,
            routesById: routesById,
            routesByShortName: routesByShortName,
            stopsById: stopsById,
            routeStopsMap: routeStopsMap,
            stopRoutesMap: stopRoutesMap,
            routeShapesMap: routeShapesMap,
            tripToRouteIdMap: tripToRouteIdMap,
            routeTripIdsMap: routeTripIdsMap,
            tripStopEntriesByTripId: tripStopEntriesByTripId
        )
    }

    private nonisolated static func parseRoutes(from directory: URL?) -> ([TransitRoute], [String: TransitRoute], [String: TransitRoute]) {
        let lines = readTextLines(named: "routes", preferredDirectory: directory)
        guard let header = lines.first else { return ([], [:], [:]) }
        let cols = splitCSV(header)
        guard let idIdx = cols.firstIndex(of: "route_id") else { return ([], [:], [:]) }
        let shortIdx = cols.firstIndex(of: "route_short_name")
        let longIdx = cols.firstIndex(of: "route_long_name")
        let colorIdx = cols.firstIndex(of: "route_color")

        var loaded: [TransitRoute] = []
        var byId: [String: TransitRoute] = [:]
        var byShort: [String: TransitRoute] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let p = splitCSV(line)
            guard p.indices.contains(idIdx) else { continue }
            let id = p[idIdx]
            let shortName = shortIdx.flatMap { p.indices.contains($0) ? p[$0] : nil } ?? id
            let longName = longIdx.flatMap { p.indices.contains($0) ? p[$0] : nil } ?? ""
            let color = colorIdx.flatMap { p.indices.contains($0) ? p[$0] : nil }
            let r = TransitRoute(id: id, shortName: shortName, longName: longName, colorHex: color)
            loaded.append(r)
            byId[id] = r
            byShort[shortName.uppercased()] = r
        }
        return (loaded, byId, byShort)
    }

    private nonisolated static func parseStops(from directory: URL?) -> ([BusStop], [String: BusStop]) {
        let lines = readTextLines(named: "stops", preferredDirectory: directory)
        guard let header = lines.first else { return ([], [:]) }
        let cols = splitCSV(header)
        guard let idIdx = cols.firstIndex(of: "stop_id"),
              let nameIdx = cols.firstIndex(of: "stop_name"),
              let latIdx = cols.firstIndex(of: "stop_lat"),
              let lonIdx = cols.firstIndex(of: "stop_lon") else { return ([], [:]) }

        var loaded: [BusStop] = []
        var byId: [String: BusStop] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let p = splitCSV(line)
            guard p.indices.contains(idIdx),
                  p.indices.contains(nameIdx),
                  p.indices.contains(latIdx),
                  p.indices.contains(lonIdx),
                  let lat = Double(p[latIdx]),
                  let lon = Double(p[lonIdx]) else { continue }
            let stop = BusStop(id: p[idIdx], name: p[nameIdx], latitude: lat, longitude: lon)
            loaded.append(stop)
            byId[stop.id] = stop
        }
        return (loaded, byId)
    }

    private nonisolated static func parseTripsAndShapes(from directory: URL?) -> ([String: String], [String: [String]], [String: [[CLLocationCoordinate2D]]]) {
        let tripLines = readTextLines(named: "trips", preferredDirectory: directory)
        guard let tHeader = tripLines.first else { return ([:], [:], [:]) }
        let tCols = splitCSV(tHeader)
        guard let routeIdx = tCols.firstIndex(of: "route_id"),
              let tripIdx = tCols.firstIndex(of: "trip_id") else { return ([:], [:], [:]) }
        let shapeIdx = tCols.firstIndex(of: "shape_id")

        var tripToRoute: [String: String] = [:]
        var routeTrips: [String: [String]] = [:]
        var routeShapeIds: [String: Set<String>] = [:]
        for line in tripLines.dropFirst() where !line.isEmpty {
            let p = splitCSV(line)
            guard p.indices.contains(routeIdx), p.indices.contains(tripIdx) else { continue }
            let routeId = p[routeIdx]
            let tripId = p[tripIdx]
            tripToRoute[tripId] = routeId
            routeTrips[routeId, default: []].append(tripId)
            if let sIdx = shapeIdx, p.indices.contains(sIdx), !p[sIdx].isEmpty {
                routeShapeIds[routeId, default: []].insert(p[sIdx])
            }
        }

        let shapeLines = readTextLines(named: "shapes", preferredDirectory: directory)
        guard let sHeader = shapeLines.first else { return (tripToRoute, routeTrips, [:]) }
        let sCols = splitCSV(sHeader)
        guard let idIdx = sCols.firstIndex(of: "shape_id"),
              let latIdx = sCols.firstIndex(of: "shape_pt_lat"),
              let lonIdx = sCols.firstIndex(of: "shape_pt_lon"),
              let seqIdx = sCols.firstIndex(of: "shape_pt_sequence") else { return (tripToRoute, routeTrips, [:]) }

        var rawShapes: [String: [(seq: Int, coord: CLLocationCoordinate2D)]] = [:]
        for line in shapeLines.dropFirst() where !line.isEmpty {
            let p = splitCSV(line)
            guard p.indices.contains(idIdx),
                  p.indices.contains(latIdx),
                  p.indices.contains(lonIdx),
                  p.indices.contains(seqIdx),
                  let lat = Double(p[latIdx]),
                  let lon = Double(p[lonIdx]),
                  let seq = Int(p[seqIdx]) else { continue }
            rawShapes[p[idIdx], default: []].append((seq, CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        }

        let sortedShapes: [String: [CLLocationCoordinate2D]] = rawShapes.mapValues { pts in
            pts.sorted { $0.seq < $1.seq }.map(\.coord)
        }

        var routeShapes: [String: [[CLLocationCoordinate2D]]] = [:]
        for (routeId, shapeIds) in routeShapeIds {
            routeShapes[routeId] = shapeIds.compactMap { sortedShapes[$0] }
        }
        return (tripToRoute, routeTrips, routeShapes)
    }

    private nonisolated static func parseTimeSeconds(_ raw: String) -> Int32 {
        let parts = raw.split(separator: ":")
        guard parts.count == 3,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              let s = Int(parts[2]),
              h >= 0, (0..<60).contains(m), (0..<60).contains(s) else {
            return -1
        }
        return Int32(h * 3600 + m * 60 + s)
    }

    private nonisolated static func interpolateTimes(_ entries: inout [TripStopEntry]) {
        var prevKnownIdx: Int?
        for idx in entries.indices where entries[idx].timeSeconds >= 0 {
            if let startIdx = prevKnownIdx, idx - startIdx > 1 {
                let startSec = Double(entries[startIdx].timeSeconds)
                let endSec = Double(entries[idx].timeSeconds)
                let span = Double(idx - startIdx)
                for fillIdx in (startIdx + 1)..<idx {
                    let fraction = Double(fillIdx - startIdx) / span
                    let interpolated = Int32((startSec + (endSec - startSec) * fraction).rounded())
                    entries[fillIdx] = TripStopEntry(
                        sequence: entries[fillIdx].sequence,
                        stopId: entries[fillIdx].stopId,
                        timeSeconds: interpolated
                    )
                }
            }
            prevKnownIdx = idx
        }
    }

    private nonisolated static func parseStopTimesToLinkRoutes(
        from directory: URL?,
        tripToRouteIdMap: [String: String],
        stopsById: [String: BusStop]
    ) -> ([String: [BusStop]], [String: Set<String>], [String: [TripStopEntry]]) {
        let lines = readTextLines(named: "stop_times", preferredDirectory: directory)
        guard let header = lines.first else { return ([:], [:], [:]) }
        let cols = splitCSV(header)
        guard let tripIdx = cols.firstIndex(of: "trip_id"),
              let stopIdx = cols.firstIndex(of: "stop_id") else { return ([:], [:], [:]) }
        let seqIdx = cols.firstIndex(of: "stop_sequence")
        let arrIdx = cols.firstIndex(of: "arrival_time")
        let depIdx = cols.firstIndex(of: "departure_time")

        var routeStopIds: [String: Set<String>] = [:]
        var stopRoutes: [String: Set<String>] = [:]
        var rawTripEntries: [String: [TripStopEntry]] = [:]

        for line in lines.dropFirst() where !line.isEmpty {
            let p = splitCSV(line)
            guard p.indices.contains(tripIdx), p.indices.contains(stopIdx) else { continue }
            let tripId = p[tripIdx]
            let rawStopId = p[stopIdx]
            let canonicalStopId = stopsById[rawStopId]?.id ?? rawStopId

            if let routeId = tripToRouteIdMap[tripId] {
                routeStopIds[routeId, default: []].insert(canonicalStopId)
                stopRoutes[canonicalStopId, default: []].insert(routeId)
            }

            let seq = seqIdx.flatMap { p.indices.contains($0) ? Int(p[$0]) : nil } ?? (rawTripEntries[tripId]?.count ?? 0)
            let rawTime = (depIdx.flatMap { p.indices.contains($0) ? p[$0] : nil })
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? (arrIdx.flatMap { p.indices.contains($0) ? p[$0] : nil })
                ?? ""
            let timeSec = rawTime.isEmpty ? Int32(-1) : parseTimeSeconds(rawTime)
            rawTripEntries[tripId, default: []].append(
                TripStopEntry(sequence: seq, stopId: canonicalStopId, timeSeconds: timeSec)
            )
        }

        var routeStops: [String: [BusStop]] = [:]
        for (routeId, ids) in routeStopIds {
            routeStops[routeId] = ids.compactMap { stopsById[$0] }
        }

        let sortedTripEntries = rawTripEntries.mapValues { entries -> [TripStopEntry] in
            var sorted = entries.sorted { $0.sequence < $1.sequence }
            interpolateTimes(&sorted)
            return sorted
        }
        return (routeStops, stopRoutes, sortedTripEntries)
    }

    private func parseSunRailFiles() {
        let stopLines = Self.readTextLines(named: "sunrail_stops", preferredDirectory: nil)
        if let header = stopLines.first {
            let cols = Self.splitCSV(header)
            if let idIdx = cols.firstIndex(of: "stop_id"),
               let nameIdx = cols.firstIndex(of: "stop_name"),
               let latIdx = cols.firstIndex(of: "stop_lat"),
               let lonIdx = cols.firstIndex(of: "stop_lon") {
                sunRailStops = stopLines.dropFirst().compactMap { line in
                    let p = Self.splitCSV(line)
                    guard p.indices.contains(idIdx),
                          p.indices.contains(nameIdx),
                          p.indices.contains(latIdx),
                          p.indices.contains(lonIdx),
                          let lat = Double(p[latIdx]),
                          let lon = Double(p[lonIdx]) else { return nil }
                    return BusStop(id: p[idIdx], name: p[nameIdx], latitude: lat, longitude: lon)
                }
            }
        }

        let shapeLines = Self.readTextLines(named: "sunrail_shapes", preferredDirectory: nil)
        if let header = shapeLines.first {
            let cols = Self.splitCSV(header)
            if let idIdx = cols.firstIndex(of: "shape_id"),
               let latIdx = cols.firstIndex(of: "shape_pt_lat"),
               let lonIdx = cols.firstIndex(of: "shape_pt_lon"),
               let seqIdx = cols.firstIndex(of: "shape_pt_sequence") {
                var grouped: [String: [(Int, CLLocationCoordinate2D)]] = [:]
                for line in shapeLines.dropFirst() where !line.isEmpty {
                    let p = Self.splitCSV(line)
                    guard p.indices.contains(idIdx),
                          p.indices.contains(latIdx),
                          p.indices.contains(lonIdx),
                          p.indices.contains(seqIdx),
                          let lat = Double(p[latIdx]),
                          let lon = Double(p[lonIdx]),
                          let seq = Int(p[seqIdx]) else { continue }
                    grouped[p[idIdx], default: []].append((seq, CLLocationCoordinate2D(latitude: lat, longitude: lon)))
                }
                sunRailShapeCoordinates = grouped.values.map {
                    $0.sorted { $0.0 < $1.0 }.map(\.1)
                }
            }
        }
    }
}
