import Foundation
import CoreLocation
import Combine

@MainActor
final class LynxFeedService: ObservableObject {
    static let shared = LynxFeedService()

    @Published private(set) var liveBuses: [LiveBus] = []
    @Published private(set) var tripDelaysByTripId: [String: Int] = [:]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var isPolling = false

    private let vehiclePositionsURL = URL(string: "http://gtfsrt.golynx.com/gtfsrt/GTFS_VehiclePositions.pb")!
    private let tripUpdatesURL = URL(string: "http://gtfsrt.golynx.com/gtfsrt/GTFS_TripUpdates.pb")!

    private var pollingTask: Task<Void, Never>?
    private var activeRefreshTask: Task<Void, Never>?
    private var lastVehiclePositionsData: Data?
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        self.session = URLSession(configuration: config)
    }

    // MARK: - Polling Lifecycle

    func startPolling(intervalSeconds: TimeInterval = 15) {
        guard pollingTask == nil else { return }
        isPolling = true

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshFeeds()
                let nanos = UInt64(max(5, intervalSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        isPolling = false
    }

    func refreshFeeds() async {
        if let existingTask = activeRefreshTask {
            await existingTask.value
            return
        }

        let task = Task { @MainActor in
            async let vehicleDataResult: Result<Data, Error> = {
                do {
                    return .success(try await fetchData(from: vehiclePositionsURL))
                } catch {
                    return .failure(error)
                }
            }()
            async let tripDataResult: Result<Data, Error> = {
                do {
                    return .success(try await fetchData(from: tripUpdatesURL))
                } catch {
                    return .failure(error)
                }
            }()

            let (vehicleResult, tripResult) = await (vehicleDataResult, tripDataResult)

            var firstError: Error?

            switch vehicleResult {
            case .success(let vehicleData):
                self.lastVehiclePositionsData = vehicleData
                let parsedBuses = GTFSRealtimeDecoder.decodeVehiclePositions(from: vehicleData)
                self.liveBuses = parsedBuses
                self.lastUpdated = Date()

                if parsedBuses.contains(where: { TransitStaticStore.shared.route(for: $0.routeId) == nil }) {
                    Task {
                        await TransitStaticStore.shared.refreshLiveGTFSIfNeeded(force: true)
                    }
                }
            case .failure(let error):
                firstError = error
            }

            switch tripResult {
            case .success(let tripData):
                let parsedDelays = GTFSRealtimeDecoder.decodeTripDelays(from: tripData)
                self.tripDelaysByTripId = parsedDelays
            case .failure(let error):
                if firstError == nil {
                    firstError = error
                }
            }

            self.lastErrorMessage = firstError?.localizedDescription
        }

        activeRefreshTask = task
        await task.value
        activeRefreshTask = nil
    }

    func redecodeLatestVehiclePositions() {
        guard let data = lastVehiclePositionsData else { return }
        self.liveBuses = GTFSRealtimeDecoder.decodeVehiclePositions(from: data)
    }

    private func fetchData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Incoming Arrivals for a Stop

    func incomingArrivals(
        for stop: BusStop,
        routeIdFilter: String? = nil,
        limit: Int = 6
    ) -> [IncomingBusArrival] {
        let stopLocation = CLLocation(latitude: stop.latitude, longitude: stop.longitude)
        let stopServingRoutes = TransitStaticStore.shared.routeIds(for: stop.id)
        let formatter = DateFormatter()
        formatter.timeStyle = .short

        let arrivals: [IncomingBusArrival] = liveBuses.compactMap { bus in
            if let routeIdFilter {
                guard bus.routeId == routeIdFilter else { return nil }
            } else if !stopServingRoutes.isEmpty {
                guard stopServingRoutes.contains(bus.routeId) else { return nil }
            }

            let busLocation = CLLocation(latitude: bus.latitude, longitude: bus.longitude)
            let distanceMeters = stopLocation.distance(from: busLocation)

            // Ignore buses more than ~12 miles away unless filtered to a specific route
            if routeIdFilter == nil && distanceMeters > 19_300 {
                return nil
            }

            let delaySec = bus.tripId.flatMap { tripDelaysByTripId[$0] }
            // Average urban transit speed ~8.5 m/s (~19 mph) including stop dwell time
            let travelSeconds = Int((distanceMeters / 8.5).rounded())
            let adjustedEtaSeconds = max(30, travelSeconds + max(0, delaySec ?? 0))
            let etaDate = Date().addingTimeInterval(TimeInterval(adjustedEtaSeconds))

            return IncomingBusArrival(
                id: bus.id,
                bus: bus,
                distanceMeters: distanceMeters,
                delaySeconds: delaySec,
                etaSeconds: adjustedEtaSeconds,
                expectedArrivalText: formatter.string(from: etaDate)
            )
        }

        return Array(
            arrivals
                .sorted { ($0.etaSeconds ?? Int.max) < ($1.etaSeconds ?? Int.max) }
                .prefix(limit)
        )
    }
}

// MARK: - Zero-Dependency GTFS-RT Protobuf Wire Decoder

private enum GTFSRealtimeDecoder {
    struct WireReader {
        let bytes: [UInt8]
        var index: Int = 0

        var isAtEnd: Bool { index >= bytes.count }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return result
                }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        mutating func readBytes(count: Int) -> [UInt8]? {
            guard count >= 0, index + count <= bytes.count else { return nil }
            let slice = Array(bytes[index..<(index + count)])
            index += count
            return slice
        }

        mutating func readFloat32() -> Float? {
            guard let raw = readBytes(count: 4) else { return nil }
            let bits = UInt32(raw[0])
                | (UInt32(raw[1]) << 8)
                | (UInt32(raw[2]) << 16)
                | (UInt32(raw[3]) << 24)
            return Float(bitPattern: bits)
        }

        mutating func readFloat64() -> Double? {
            guard let raw = readBytes(count: 8) else { return nil }
            let bits = UInt64(raw[0])
                | (UInt64(raw[1]) << 8)
                | (UInt64(raw[2]) << 16)
                | (UInt64(raw[3]) << 24)
                | (UInt64(raw[4]) << 32)
                | (UInt64(raw[5]) << 40)
                | (UInt64(raw[6]) << 48)
                | (UInt64(raw[7]) << 56)
            return Double(bitPattern: bits)
        }

        mutating func skipField(wireType: Int) -> Bool {
            switch wireType {
            case 0: // Varint
                return readVarint() != nil
            case 1: // 64-bit
                return readBytes(count: 8) != nil
            case 2: // Length-delimited
                guard let len = readVarint() else { return false }
                return readBytes(count: Int(len)) != nil
            case 5: // 32-bit
                return readBytes(count: 4) != nil
            default:
                return false
            }
        }
    }

    // FeedMessage -> field 2: repeated FeedEntity entity
    static func decodeVehiclePositions(from data: Data) -> [LiveBus] {
        var reader = WireReader(bytes: [UInt8](data))
        var buses: [LiveBus] = []

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            if fieldNumber == 2, wireType == 2,
               let len = reader.readVarint(),
               let entityBytes = reader.readBytes(count: Int(len)) {
                if let bus = decodeFeedEntityVehicle(bytes: entityBytes) {
                    buses.append(bus)
                }
            } else if !reader.skipField(wireType: wireType) {
                break
            }
        }
        return buses
    }

    // FeedEntity -> field 1: string id, field 4: VehiclePosition vehicle
    private static func decodeFeedEntityVehicle(bytes: [UInt8]) -> LiveBus? {
        var reader = WireReader(bytes: bytes)
        var entityId = UUID().uuidString
        var parsedVehicle: (tripId: String?, routeId: String?, lat: Double?, lon: Double?, bearing: Double?, label: String?, currentStopSequence: Int?, currentStopId: String?)?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNumber, wireType) {
            case (1, 2):
                if let len = reader.readVarint(), let strBytes = reader.readBytes(count: Int(len)) {
                    entityId = String(bytes: strBytes, encoding: .utf8) ?? entityId
                }
            case (4, 2):
                if let len = reader.readVarint(), let vBytes = reader.readBytes(count: Int(len)) {
                    parsedVehicle = decodeVehiclePosition(bytes: vBytes)
                }
            default:
                if !reader.skipField(wireType: wireType) { return nil }
            }
        }

        guard let v = parsedVehicle,
              let lat = v.lat,
              let lon = v.lon,
              lat != 0, lon != 0 else {
            return nil
        }

        let rawRouteId = v.routeId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTripId = v.tripId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tripResolvedRouteId = rawTripId.flatMap { TransitStaticStore.shared.tripRouteId(for: $0) }
        let resolvedRouteId: String
        if let rawRouteId, !rawRouteId.isEmpty {
            if TransitStaticStore.shared.route(for: rawRouteId) != nil || tripResolvedRouteId == nil {
                resolvedRouteId = rawRouteId
            } else {
                resolvedRouteId = tripResolvedRouteId!
            }
        } else {
            resolvedRouteId = tripResolvedRouteId ?? ""
        }

        guard !resolvedRouteId.isEmpty else { return nil }

        let trimmedStopId = v.currentStopId?.trimmingCharacters(in: .whitespacesAndNewlines)

        return LiveBus(
            id: entityId,
            routeId: resolvedRouteId,
            tripId: rawTripId?.isEmpty == false ? rawTripId : nil,
            latitude: lat,
            longitude: lon,
            bearing: v.bearing,
            label: v.label,
            currentStopSequence: v.currentStopSequence,
            currentStopId: trimmedStopId?.isEmpty == false ? trimmedStopId : nil
        )
    }

    // VehiclePosition -> field 1: TripDescriptor trip, field 2: Position position, field 3: uint32 current_stop_sequence, field 7: string stop_id, field 8: VehicleDescriptor vehicle
    private static func decodeVehiclePosition(bytes: [UInt8]) -> (tripId: String?, routeId: String?, lat: Double?, lon: Double?, bearing: Double?, label: String?, currentStopSequence: Int?, currentStopId: String?) {
        var reader = WireReader(bytes: bytes)
        var tripId: String?
        var routeId: String?
        var lat: Double?
        var lon: Double?
        var bearing: Double?
        var label: String?
        var currentStopSequence: Int?
        var currentStopId: String?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNumber, wireType) {
            case (1, 2): // TripDescriptor
                if let len = reader.readVarint(), let tBytes = reader.readBytes(count: Int(len)) {
                    let trip = decodeTripDescriptor(bytes: tBytes)
                    tripId = trip.tripId
                    routeId = trip.routeId
                }
            case (2, 2): // Position
                if let len = reader.readVarint(), let pBytes = reader.readBytes(count: Int(len)) {
                    let pos = decodePosition(bytes: pBytes)
                    lat = pos.lat
                    lon = pos.lon
                    bearing = pos.bearing
                }
            case (3, 0): // current_stop_sequence
                if let seq = reader.readVarint() {
                    currentStopSequence = Int(seq)
                }
            case (7, 2): // stop_id
                if let len = reader.readVarint(), let sBytes = reader.readBytes(count: Int(len)) {
                    currentStopId = String(bytes: sBytes, encoding: .utf8)
                }
            case (8, 2): // VehicleDescriptor
                if let len = reader.readVarint(), let dBytes = reader.readBytes(count: Int(len)) {
                    label = decodeVehicleDescriptorLabel(bytes: dBytes)
                }
            default:
                if !reader.skipField(wireType: wireType) { break }
            }
        }
        return (tripId, routeId, lat, lon, bearing, label, currentStopSequence, currentStopId)
    }

    // TripDescriptor -> field 1: string trip_id, field 5: string route_id
    private static func decodeTripDescriptor(bytes: [UInt8]) -> (tripId: String?, routeId: String?) {
        var reader = WireReader(bytes: bytes)
        var tripId: String?
        var routeId: String?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNumber, wireType) {
            case (1, 2):
                if let len = reader.readVarint(), let b = reader.readBytes(count: Int(len)) {
                    tripId = String(bytes: b, encoding: .utf8)
                }
            case (5, 2):
                if let len = reader.readVarint(), let b = reader.readBytes(count: Int(len)) {
                    routeId = String(bytes: b, encoding: .utf8)
                }
            default:
                if !reader.skipField(wireType: wireType) { break }
            }
        }
        return (tripId, routeId)
    }

    // Position -> field 1: float latitude, field 2: float longitude, field 3: float bearing
    private static func decodePosition(bytes: [UInt8]) -> (lat: Double?, lon: Double?, bearing: Double?) {
        var reader = WireReader(bytes: bytes)
        var lat: Double?
        var lon: Double?
        var bearing: Double?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNumber, wireType) {
            case (1, 5):
                if let v = reader.readFloat32() { lat = Double(v) }
            case (2, 5):
                if let v = reader.readFloat32() { lon = Double(v) }
            case (3, 5):
                if let v = reader.readFloat32() { bearing = Double(v) }
            default:
                if !reader.skipField(wireType: wireType) { break }
            }
        }
        return (lat, lon, bearing)
    }

    // VehicleDescriptor -> field 2: string label
    private static func decodeVehicleDescriptorLabel(bytes: [UInt8]) -> String? {
        var reader = WireReader(bytes: bytes)
        var label: String?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            if fieldNumber == 2, wireType == 2,
               let len = reader.readVarint(),
               let b = reader.readBytes(count: Int(len)) {
                label = String(bytes: b, encoding: .utf8)
            } else if !reader.skipField(wireType: wireType) {
                break
            }
        }
        return label
    }

    // FeedMessage -> FeedEntity -> field 3: TripUpdate
    static func decodeTripDelays(from data: Data) -> [String: Int] {
        var reader = WireReader(bytes: [UInt8](data))
        var delays: [String: Int] = [:]

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            if fieldNumber == 2, wireType == 2,
               let len = reader.readVarint(),
               let entityBytes = reader.readBytes(count: Int(len)),
               let pair = decodeFeedEntityTripUpdate(bytes: entityBytes) {
                delays[pair.tripId] = pair.delaySeconds
            } else if !reader.skipField(wireType: wireType) {
                break
            }
        }
        return delays
    }

    // FeedEntity -> field 3: TripUpdate (field 1: TripDescriptor, field 2: repeated StopTimeUpdate, field 4: int32 delay)
    private static func decodeFeedEntityTripUpdate(bytes: [UInt8]) -> (tripId: String, delaySeconds: Int)? {
        var reader = WireReader(bytes: bytes)
        var tripId: String?
        var topLevelDelay: Int?
        var firstStopDelay: Int?

        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch (fieldNumber, wireType) {
            case (3, 2): // TripUpdate
                if let len = reader.readVarint(), let tuBytes = reader.readBytes(count: Int(len)) {
                    var tuReader = WireReader(bytes: tuBytes)
                    while !tuReader.isAtEnd {
                        guard let tuTag = tuReader.readVarint() else { break }
                        let tuField = Int(tuTag >> 3)
                        let tuWire = Int(tuTag & 0x07)

                        switch (tuField, tuWire) {
                        case (1, 2):
                            if let tLen = tuReader.readVarint(), let tBytes = tuReader.readBytes(count: Int(tLen)) {
                                tripId = decodeTripDescriptor(bytes: tBytes).tripId
                            }
                        case (2, 2):
                            if firstStopDelay == nil,
                               let sLen = tuReader.readVarint(),
                               let sBytes = tuReader.readBytes(count: Int(sLen)) {
                                firstStopDelay = decodeStopTimeUpdateDelay(bytes: sBytes)
                            } else if !tuReader.skipField(wireType: tuWire) {
                                break
                            }
                        case (4, 0):
                            if let rawVarint = tuReader.readVarint() {
                                topLevelDelay = Int(Int32(bitPattern: UInt32(truncatingIfNeeded: rawVarint)))
                            }
                        default:
                            if !tuReader.skipField(wireType: tuWire) { break }
                        }
                    }
                }
            default:
                if !reader.skipField(wireType: wireType) { return nil }
            }
        }

        guard let id = tripId, let delay = topLevelDelay ?? firstStopDelay else { return nil }
        return (id, delay)
    }

    // StopTimeUpdate -> field 2: StopTimeEvent arrival (field 1: int32 delay), field 3: StopTimeEvent departure (field 1: int32 delay)
    private static func decodeStopTimeUpdateDelay(bytes: [UInt8]) -> Int? {
        var reader = WireReader(bytes: bytes)
        while !reader.isAtEnd {
            guard let tag = reader.readVarint() else { break }
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            if (fieldNumber == 2 || fieldNumber == 3), wireType == 2,
               let len = reader.readVarint(),
               let evBytes = reader.readBytes(count: Int(len)) {
                var evReader = WireReader(bytes: evBytes)
                while !evReader.isAtEnd {
                    guard let evTag = evReader.readVarint() else { break }
                    let evField = Int(evTag >> 3)
                    let evWire = Int(evTag & 0x07)
                    if evField == 1, evWire == 0, let raw = evReader.readVarint() {
                        return Int(Int32(bitPattern: UInt32(truncatingIfNeeded: raw)))
                    } else if !evReader.skipField(wireType: evWire) {
                        break
                    }
                }
            } else if !reader.skipField(wireType: wireType) {
                break
            }
        }
        return nil
    }
}
