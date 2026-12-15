import Foundation

struct LastBusNotice {
    let formattedTime: String
    let minutesUntilDeparture: Int
}

extension TransitStaticStore {
    private struct RawStopTimeRow {
        let tripId: String
        let stopId: String
        let departureTime: String
    }

    private func loadBundledTripToRoute() -> [String: String] {
        guard let url = gtfsFileURL(named: "trips"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return [:]
        }

        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        guard let header = lines.first else { return [:] }
        let cols = header.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
        guard let routeIdx = cols.firstIndex(of: "route_id"),
              let tripIdx = cols.firstIndex(of: "trip_id") else {
            return [:]
        }

        var map: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let parts = line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            }
            if parts.indices.contains(routeIdx), parts.indices.contains(tripIdx) {
                map[parts[tripIdx]] = parts[routeIdx]
            }
        }
        return map
    }

    private func loadBundledStopTimes(forStopId stopId: String) -> [RawStopTimeRow] {
        guard let url = gtfsFileURL(named: "stop_times"),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }

        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        guard let header = lines.first else { return [] }
        let cols = header.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
        guard let tripIdx = cols.firstIndex(of: "trip_id"),
              let stopIdx = cols.firstIndex(of: "stop_id") else {
            return []
        }
        let depIdx = cols.firstIndex(of: "departure_time")
        let arrIdx = cols.firstIndex(of: "arrival_time")

        var rows: [RawStopTimeRow] = []
        for line in lines.dropFirst() where !line.isEmpty {
            let parts = line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            }
            guard parts.indices.contains(tripIdx),
                  parts.indices.contains(stopIdx),
                  parts[stopIdx] == stopId else {
                continue
            }

            let dep = depIdx.flatMap { parts.indices.contains($0) ? parts[$0] : nil } ?? ""
            let arr = arrIdx.flatMap { parts.indices.contains($0) ? parts[$0] : nil } ?? ""
            let chosenTime = dep.isEmpty ? arr : dep
            if !chosenTime.isEmpty {
                rows.append(RawStopTimeRow(tripId: parts[tripIdx], stopId: stopId, departureTime: chosenTime))
            }
        }
        return rows
    }

    private func parseGtfsSeconds(_ rawTime: String) -> Int? {
        let trimmed = rawTime.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let hours = Int(parts[0]),
              let minutes = Int(parts[1]),
              let seconds = Int(parts[2]),
              hours >= 0, (0..<60).contains(minutes), (0..<60).contains(seconds) else {
            return nil
        }
        return (hours * 3600) + (minutes * 60) + seconds
    }

    private func formatSecondsOfDay(_ secondsFromMidnight: Int) -> String {
        let wrapped = secondsFromMidnight % 86_400
        let hour24 = wrapped / 3600
        let minute = (wrapped % 3600) / 60
        let period = hour24 >= 12 ? "PM" : "AM"
        let hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12
        return String(format: "%d:%02d %@", hour12, minute, period)
    }

    func lastBusWithinSixHours(
        stopId: String,
        routeId: String? = nil,
        at now: Date = Date()
    ) -> LastBusNotice? {
        let calendar = Calendar.current
        let comps = calendar.dateComponents([.hour, .minute, .second], from: now)
        let nowSeconds = ((comps.hour ?? 0) * 3600)
            + ((comps.minute ?? 0) * 60)
            + (comps.second ?? 0)

        let tripToRoute: [String: String] = routeId == nil ? [:] : loadBundledTripToRoute()
        let stopRows = loadBundledStopTimes(forStopId: stopId).filter { row in
            guard let routeId else { return true }
            return tripToRoute[row.tripId] == routeId
        }

        let departureSecondsList = stopRows.compactMap { parseGtfsSeconds($0.departureTime) }
        guard let latestDepartureSec = departureSecondsList.max() else {
            return nil
        }

        let adjustedNowSeconds = (nowSeconds < 4 * 3600 && latestDepartureSec >= 24 * 3600)
            ? nowSeconds + 86_400
            : nowSeconds

        let secondsRemaining = latestDepartureSec - adjustedNowSeconds
        let sixHoursInSeconds = 6 * 3600

        guard secondsRemaining >= 0, secondsRemaining <= sixHoursInSeconds else {
            return nil
        }

        let minutesRemaining = max(1, Int((Double(secondsRemaining) / 60.0).rounded()))
        return LastBusNotice(
            formattedTime: formatSecondsOfDay(latestDepartureSec),
            minutesUntilDeparture: minutesRemaining
        )
    }
}
