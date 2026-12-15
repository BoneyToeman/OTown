import Foundation
import CoreLocation
import Combine
import ZIPFoundation

// MARK: - SunRail Live Schedule-Tracked Train Model

struct SunRailUpcomingStop: Identifiable, Hashable {
    let id: String
    let stationName: String
    let scheduledTimeText: String
}

struct SunRailTrain: Identifiable, Hashable {
    let id: String
    let trainNumber: String
    let headsign: String
    let latitude: Double
    let longitude: Double
    let bearing: Double
    let nextStationName: String
    let nextArrivalText: String
    let upcomingStations: [SunRailUpcomingStop]

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

// MARK: - SunRail Static & Schedule-Tracked Service

@MainActor
final class SunRailService: ObservableObject {
    static let shared = SunRailService()

    @Published private(set) var activeTrains: [SunRailTrain] = []
    @Published private(set) var lastUpdated: Date?

    private struct CalendarRule: Sendable {
        let serviceId: String
        let weekdays: [Bool] // Sun=0 ... Sat=6
        let startDate: String // yyyyMMdd
        let endDate: String   // yyyyMMdd
    }

    private struct StopTimeEntry: Sendable {
        let sequence: Int
        let stopId: String
        let arrivalSec: Int
        let departureSec: Int
    }

    private struct TripRecord: Sendable {
        let tripId: String
        let serviceId: String
        let headsign: String
        let shortName: String
        let shapeId: String
        let stopTimes: [StopTimeEntry]
    }

    private struct ParsedSunRailData: Sendable {
        let calendars: [String: CalendarRule]
        let stopsById: [String: BusStop]
        let shapesById: [String: [CLLocationCoordinate2D]]
        let trips: [TripRecord]
    }

    private var parsedData = ParsedSunRailData(calendars: [:], stopsById: [:], shapesById: [:], trips: [])
    private var activeSyncTask: Task<Void, Never>?

    private nonisolated static let sunRailGTFSZipURL = URL(string: "https://corporate.sunrail.com/gtfs/google_transit.zip")!
    private nonisolated static let lastCheckedKey = "sunrail_gtfs_last_checked_at"
    private nonisolated static let etagKey = "sunrail_gtfs_etag"
    private nonisolated static let lastModifiedKey = "sunrail_gtfs_last_modified"

    private nonisolated static var liveDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LiveSunRailGTFS", isDirectory: true)
    }

    private init() {
        let dir = Self.hasCachedLiveFiles() ? Self.liveDirectory : nil
        self.parsedData = Self.loadData(from: dir)
        updateActiveTrains()
    }

    func updateActiveTrains(at now: Date = Date()) {
        let easternTZ = TimeZone(identifier: "America/New_York") ?? .current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = easternTZ

        let comps = cal.dateComponents([.year, .month, .day, .weekday, .hour, .minute, .second], from: now)
        let weekdayIndex = (comps.weekday ?? 1) - 1 // 0 = Sunday .. 6 = Saturday
        let todayStr = String(format: "%04d%02d%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
        let nowSec = ((comps.hour ?? 0) * 3600) + ((comps.minute ?? 0) * 60) + (comps.second ?? 0)

        let activeServiceIds = Set(
            parsedData.calendars.values.compactMap { rule -> String? in
                guard todayStr >= rule.startDate, todayStr <= rule.endDate else { return nil }
                guard rule.weekdays.indices.contains(weekdayIndex), rule.weekdays[weekdayIndex] else { return nil }
                return rule.serviceId
            }
        )

        var computed: [SunRailTrain] = []
        for trip in parsedData.trips {
            guard activeServiceIds.contains(trip.serviceId),
                  let first = trip.stopTimes.first,
                  let last = trip.stopTimes.last else {
                continue
            }

            let adjustedNow: Int = (nowSec < 4 * 3600 && last.arrivalSec >= 24 * 3600)
                ? nowSec + 86_400
                : nowSec

            guard adjustedNow >= first.departureSec, adjustedNow <= last.arrivalSec else {
                continue
            }

            // Locate current segment or dwell stop
            var prevEntry = first
            var nextEntry = last
            var nextStartIndex = 1
            var fraction = 0.0

            for idx in 0..<(trip.stopTimes.count - 1) {
                let a = trip.stopTimes[idx]
                let b = trip.stopTimes[idx + 1]
                if adjustedNow >= a.arrivalSec && adjustedNow <= a.departureSec {
                    prevEntry = a
                    nextEntry = b
                    nextStartIndex = idx + 1
                    fraction = 0.0
                    break
                } else if adjustedNow > a.departureSec && adjustedNow <= b.arrivalSec {
                    prevEntry = a
                    nextEntry = b
                    nextStartIndex = idx + 1
                    let span = max(1, b.arrivalSec - a.departureSec)
                    fraction = min(1.0, max(0.0, Double(adjustedNow - a.departureSec) / Double(span)))
                    break
                }
            }

            guard let prevStop = parsedData.stopsById[prevEntry.stopId],
                  let nextStop = parsedData.stopsById[nextEntry.stopId] else {
                continue
            }

            let interpolated = interpolateAlongShape(
                shapeId: trip.shapeId,
                from: prevStop.coordinate,
                to: nextStop.coordinate,
                fraction: fraction
            )

            let upcoming = trip.stopTimes[nextStartIndex...].prefix(5).compactMap { entry -> SunRailUpcomingStop? in
                guard let stop = parsedData.stopsById[entry.stopId] else { return nil }
                return SunRailUpcomingStop(
                    id: "\(trip.tripId)-\(entry.sequence)",
                    stationName: stop.name,
                    scheduledTimeText: Self.formatClockTime(seconds: entry.arrivalSec)
                )
            }

            computed.append(
                SunRailTrain(
                    id: trip.tripId,
                    trainNumber: trip.shortName.isEmpty ? trip.tripId : trip.shortName,
                    headsign: trip.headsign.isEmpty ? "SunRail" : trip.headsign,
                    latitude: interpolated.coordinate.latitude,
                    longitude: interpolated.coordinate.longitude,
                    bearing: interpolated.bearing,
                    nextStationName: nextStop.name,
                    nextArrivalText: Self.formatClockTime(seconds: nextEntry.arrivalSec),
                    upcomingStations: upcoming
                )
            )
        }

        self.activeTrains = computed
        self.lastUpdated = now
    }

    private func interpolateAlongShape(
        shapeId: String,
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        fraction: Double
    ) -> (coordinate: CLLocationCoordinate2D, bearing: Double) {
        if let shape = parsedData.shapesById[shapeId], shape.count >= 2 {
            let fromLoc = CLLocation(latitude: from.latitude, longitude: from.longitude)
            let toLoc = CLLocation(latitude: to.latitude, longitude: to.longitude)
            let startIdx = shape.indices.min(by: {
                fromLoc.distance(from: CLLocation(latitude: shape[$0].latitude, longitude: shape[$0].longitude))
                < fromLoc.distance(from: CLLocation(latitude: shape[$1].latitude, longitude: shape[$1].longitude))
            }) ?? 0
            let endIdx = shape.indices.min(by: {
                toLoc.distance(from: CLLocation(latitude: shape[$0].latitude, longitude: shape[$0].longitude))
                < toLoc.distance(from: CLLocation(latitude: shape[$1].latitude, longitude: shape[$1].longitude))
            }) ?? (shape.count - 1)

            if startIdx < endIdx {
                let slice = Array(shape[startIdx...endIdx])
                var cumDistances: [Double] = [0]
                for i in 1..<slice.count {
                    let prev = CLLocation(latitude: slice[i - 1].latitude, longitude: slice[i - 1].longitude)
                    let curr = CLLocation(latitude: slice[i].latitude, longitude: slice[i].longitude)
                    cumDistances.append(cumDistances[i - 1] + prev.distance(from: curr))
                }
                let totalDist = cumDistances.last ?? 0
                if totalDist > 1 {
                    let targetDist = totalDist * fraction
                    for i in 1..<slice.count where cumDistances[i] >= targetDist {
                        let segLen = max(0.001, cumDistances[i] - cumDistances[i - 1])
                        let segFrac = (targetDist - cumDistances[i - 1]) / segLen
                        let a = slice[i - 1]
                        let b = slice[i]
                        let coord = CLLocationCoordinate2D(
                            latitude: a.latitude + (b.latitude - a.latitude) * segFrac,
                            longitude: a.longitude + (b.longitude - a.longitude) * segFrac
                        )
                        return (coord, bearingDegrees(from: a, to: b))
                    }
                }
            }
        }

        let coord = CLLocationCoordinate2D(
            latitude: from.latitude + (to.latitude - from.latitude) * fraction,
            longitude: from.longitude + (to.longitude - from.longitude) * fraction
        )
        return (coord, bearingDegrees(from: from, to: to))
    }

    private func bearingDegrees(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let lat1 = from.latitude * .pi / 180.0
        let lon1 = from.longitude * .pi / 180.0
        let lat2 = to.latitude * .pi / 180.0
        let lon2 = to.longitude * .pi / 180.0
        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let deg = atan2(y, x) * 180.0 / .pi
        return (deg + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    // MARK: - Live Static GTFS Sync (corporate.sunrail.com)

    func refreshScheduleIfNeeded() async {
        if let existing = activeSyncTask {
            await existing.value
            return
        }

        let hasCached = Self.hasCachedLiveFiles()
        let lastChecked = UserDefaults.standard.double(forKey: Self.lastCheckedKey)
        if hasCached, lastChecked > 0, Date().timeIntervalSince1970 - lastChecked < 12 * 3600 {
            return
        }

        let task = Task { @MainActor in
            let updated = await Task.detached(priority: .utility) {
                await Self.downloadAndParseSunRailGTFS(hasCached: hasCached)
            }.value
            if let updated, !updated.trips.isEmpty {
                self.parsedData = updated
                self.updateActiveTrains()
            }
        }

        activeSyncTask = task
        await task.value
        activeSyncTask = nil
    }

    private nonisolated static func hasCachedLiveFiles() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: liveDirectory.appendingPathComponent("trips.txt").path)
            && fm.fileExists(atPath: liveDirectory.appendingPathComponent("stop_times.txt").path)
    }

    private nonisolated static func downloadAndParseSunRailGTFS(hasCached: Bool) async -> ParsedSunRailData? {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        let session = URLSession(configuration: config)

        var request = URLRequest(url: sunRailGTFSZipURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if hasCached {
            if let etag = UserDefaults.standard.string(forKey: etagKey) {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastMod = UserDefaults.standard.string(forKey: lastModifiedKey) {
                request.setValue(lastMod, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 304 {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckedKey)
                return nil
            }
            guard (200...299).contains(http.statusCode), !data.isEmpty else { return nil }

            let parsed = try extractAndParseSunRailZip(data: data)
            if parsed != nil {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckedKey)
                if let etag = http.value(forHTTPHeaderField: "ETag") {
                    UserDefaults.standard.set(etag, forKey: etagKey)
                }
                if let lastMod = http.value(forHTTPHeaderField: "Last-Modified") {
                    UserDefaults.standard.set(lastMod, forKey: lastModifiedKey)
                }
            }
            return parsed
        } catch {
            return nil
        }
    }

    private nonisolated static func extractAndParseSunRailZip(data: Data) throws -> ParsedSunRailData? {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("sunrail-gtfs-\(UUID().uuidString)", isDirectory: true)
        let zipURL = workDir.appendingPathComponent("google_transit.zip")
        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        try data.write(to: zipURL, options: .atomic)
        try fm.unzipItem(at: zipURL, to: extractDir)

        let targetFiles = ["calendar.txt", "stops.txt", "trips.txt", "stop_times.txt", "shapes.txt"]
        var found: [String: URL] = [:]
        if let enumerator = fm.enumerator(at: extractDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in enumerator {
                let lower = url.lastPathComponent.lowercased()
                if targetFiles.contains(lower), found[lower] == nil {
                    found[lower] = url
                }
            }
        }

        guard found["trips.txt"] != nil, found["stop_times.txt"] != nil else { return nil }

        try fm.createDirectory(at: liveDirectory, withIntermediateDirectories: true)
        for name in targetFiles {
            guard let src = found[name] else { continue }
            let dst = liveDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        }

        let parsed = loadData(from: liveDirectory)
        return parsed.trips.isEmpty ? nil : parsed
    }

    // MARK: - CSV Parsing

    private nonisolated static func readLines(liveName: String, bundleName: String, directory: URL?) -> [String] {
        let url: URL?
        if let directory {
            let candidate = directory.appendingPathComponent("\(liveName).txt")
            url = FileManager.default.fileExists(atPath: candidate.path)
                ? candidate
                : Bundle.main.url(forResource: bundleName, withExtension: "txt")
        } else {
            url = Bundle.main.url(forResource: bundleName, withExtension: "txt")
        }
        guard let fileURL = url,
              let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        return raw.split(whereSeparator: \.isNewline).map(String.init)
    }

    private nonisolated static func splitCSV(_ line: String) -> [String] {
        line.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
    }

    private nonisolated static func parseSeconds(_ raw: String) -> Int? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 3,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              let s = Int(parts[2]),
              h >= 0, (0..<60).contains(m), (0..<60).contains(s) else {
            return nil
        }
        return h * 3600 + m * 60 + s
    }

    private static func formatClockTime(seconds: Int) -> String {
        let wrapped = seconds % 86_400
        let h24 = wrapped / 3600
        let m = (wrapped % 3600) / 60
        let period = h24 >= 12 ? "PM" : "AM"
        let h12 = h24 % 12 == 0 ? 12 : h24 % 12
        return String(format: "%d:%02d %@", h12, m, period)
    }

    private nonisolated static func loadData(from directory: URL?) -> ParsedSunRailData {
        // Calendar
        var calendars: [String: CalendarRule] = [:]
        let calLines = readLines(liveName: "calendar", bundleName: "sunrail_calendar", directory: directory)
        if let header = calLines.first {
            let cols = splitCSV(header)
            if let sIdx = cols.firstIndex(of: "service_id"),
               let sunIdx = cols.firstIndex(of: "sunday"),
               let monIdx = cols.firstIndex(of: "monday"),
               let tueIdx = cols.firstIndex(of: "tuesday"),
               let wedIdx = cols.firstIndex(of: "wednesday"),
               let thuIdx = cols.firstIndex(of: "thursday"),
               let friIdx = cols.firstIndex(of: "friday"),
               let satIdx = cols.firstIndex(of: "saturday"),
               let startIdx = cols.firstIndex(of: "start_date"),
               let endIdx = cols.firstIndex(of: "end_date") {
                for line in calLines.dropFirst() where !line.isEmpty {
                    let p = splitCSV(line)
                    guard p.indices.contains(sIdx), p.indices.contains(endIdx) else { continue }
                    let rule = CalendarRule(
                        serviceId: p[sIdx],
                        weekdays: [p[sunIdx] == "1", p[monIdx] == "1", p[tueIdx] == "1", p[wedIdx] == "1", p[thuIdx] == "1", p[friIdx] == "1", p[satIdx] == "1"],
                        startDate: p[startIdx],
                        endDate: p[endIdx]
                    )
                    calendars[rule.serviceId] = rule
                }
            }
        }

        // Stops
        var stopsById: [String: BusStop] = [:]
        let stopLines = readLines(liveName: "stops", bundleName: "sunrail_stops", directory: directory)
        if let header = stopLines.first {
            let cols = splitCSV(header)
            if let idIdx = cols.firstIndex(of: "stop_id"),
               let nameIdx = cols.firstIndex(of: "stop_name"),
               let latIdx = cols.firstIndex(of: "stop_lat"),
               let lonIdx = cols.firstIndex(of: "stop_lon") {
                for line in stopLines.dropFirst() where !line.isEmpty {
                    let p = splitCSV(line)
                    guard p.indices.contains(idIdx),
                          p.indices.contains(nameIdx),
                          p.indices.contains(latIdx),
                          p.indices.contains(lonIdx),
                          let lat = Double(p[latIdx]),
                          let lon = Double(p[lonIdx]) else { continue }
                    stopsById[p[idIdx]] = BusStop(id: p[idIdx], name: p[nameIdx], latitude: lat, longitude: lon)
                }
            }
        }

        // Shapes
        var shapesById: [String: [CLLocationCoordinate2D]] = [:]
        let shapeLines = readLines(liveName: "shapes", bundleName: "sunrail_shapes", directory: directory)
        if let header = shapeLines.first {
            let cols = splitCSV(header)
            if let idIdx = cols.firstIndex(of: "shape_id"),
               let latIdx = cols.firstIndex(of: "shape_pt_lat"),
               let lonIdx = cols.firstIndex(of: "shape_pt_lon"),
               let seqIdx = cols.firstIndex(of: "shape_pt_sequence") {
                var raw: [String: [(Int, CLLocationCoordinate2D)]] = [:]
                for line in shapeLines.dropFirst() where !line.isEmpty {
                    let p = splitCSV(line)
                    guard p.indices.contains(idIdx),
                          p.indices.contains(latIdx),
                          p.indices.contains(lonIdx),
                          p.indices.contains(seqIdx),
                          let lat = Double(p[latIdx]),
                          let lon = Double(p[lonIdx]),
                          let seq = Int(p[seqIdx]) else { continue }
                    raw[p[idIdx], default: []].append((seq, CLLocationCoordinate2D(latitude: lat, longitude: lon)))
                }
                shapesById = raw.mapValues { $0.sorted { $0.0 < $1.0 }.map(\.1) }
            }
        }

        // Stop times grouped by trip
        var stopTimesByTrip: [String: [StopTimeEntry]] = [:]
        let stLines = readLines(liveName: "stop_times", bundleName: "sunrail_stop_times", directory: directory)
        if let header = stLines.first {
            let cols = splitCSV(header)
            if let tripIdx = cols.firstIndex(of: "trip_id"),
               let seqIdx = cols.firstIndex(of: "stop_sequence"),
               let stopIdx = cols.firstIndex(of: "stop_id"),
               let arrIdx = cols.firstIndex(of: "arrival_time"),
               let depIdx = cols.firstIndex(of: "departure_time") {
                for line in stLines.dropFirst() where !line.isEmpty {
                    let p = splitCSV(line)
                    guard p.indices.contains(tripIdx),
                          p.indices.contains(seqIdx),
                          p.indices.contains(stopIdx),
                          let seq = Int(p[seqIdx]),
                          let arr = parseSeconds(p[arrIdx]),
                          let dep = parseSeconds(p[depIdx]) else { continue }
                    stopTimesByTrip[p[tripIdx], default: []].append(
                        StopTimeEntry(sequence: seq, stopId: p[stopIdx], arrivalSec: arr, departureSec: dep)
                    )
                }
            }
        }

        // Trips
        var trips: [TripRecord] = []
        let tripLines = readLines(liveName: "trips", bundleName: "sunrail_trips", directory: directory)
        if let header = tripLines.first {
            let cols = splitCSV(header)
            if let tripIdx = cols.firstIndex(of: "trip_id"),
               let serviceIdx = cols.firstIndex(of: "service_id") {
                let headIdx = cols.firstIndex(of: "trip_headsign")
                let shortIdx = cols.firstIndex(of: "trip_short_name")
                let shapeIdx = cols.firstIndex(of: "shape_id")

                for line in tripLines.dropFirst() where !line.isEmpty {
                    let p = splitCSV(line)
                    guard p.indices.contains(tripIdx), p.indices.contains(serviceIdx) else { continue }
                    let tid = p[tripIdx]
                    let sortedStops = (stopTimesByTrip[tid] ?? []).sorted { $0.sequence < $1.sequence }
                    guard sortedStops.count >= 2 else { continue }
                    trips.append(
                        TripRecord(
                            tripId: tid,
                            serviceId: p[serviceIdx],
                            headsign: headIdx.flatMap { p.indices.contains($0) ? p[$0] : nil } ?? "",
                            shortName: shortIdx.flatMap { p.indices.contains($0) ? p[$0] : nil } ?? tid,
                            shapeId: shapeIdx.flatMap { p.indices.contains($0) ? p[$0] : nil } ?? "",
                            stopTimes: sortedStops
                        )
                    )
                }
            }
        }

        return ParsedSunRailData(calendars: calendars, stopsById: stopsById, shapesById: shapesById, trips: trips)
    }
}
