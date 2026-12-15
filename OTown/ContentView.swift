import SwiftUI
import MapKit
import CoreLocation
import Combine

// MARK: - Location Manager

@MainActor
final class TransitLocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var lastLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 4
        authorizationStatus = manager.authorizationStatus
    }

    func requestWhenInUsePermission() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            manager.startUpdatingLocation()
            if let current = manager.location {
                lastLocation = current
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
            if let current = manager.location {
                lastLocation = current
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let latest = locations.last {
            lastLocation = latest
        }
    }
}

// MARK: - Destination Search Completer

@MainActor
final class DestinationSearchCompleter: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var completions: [MKLocalSearchCompletion] = []

    private let completer = MKLocalSearchCompleter()
    private var latestFragment = ""

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address, .query]
        completer.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792),
            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
        )
    }

    func updateQuery(_ rawQuery: String, near center: CLLocationCoordinate2D) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        latestFragment = trimmed
        guard !trimmed.isEmpty else {
            completions = []
            completer.queryFragment = ""
            return
        }
        completer.region = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
        )
        completer.queryFragment = trimmed
    }

    func clear() {
        latestFragment = ""
        completions = []
        completer.queryFragment = ""
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        MainActor.assumeIsolated {
            guard !self.latestFragment.isEmpty else {
                self.completions = []
                return
            }
            self.completions = completer.results
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            if self.latestFragment.isEmpty {
                self.completions = []
            }
        }
    }
}

// MARK: - Route Sorting

private enum RouteSortOrder: String, CaseIterable, Identifiable {
    case ascending = "Ascending"
    case descending = "Descending"
    case nearest = "Nearest to Me"

    var id: String { rawValue }
}

// MARK: - Main Transit View

struct ContentView: View {
    @StateObject private var locationManager = TransitLocationManager()
    @StateObject private var searchCompleter = DestinationSearchCompleter()
    @StateObject private var disneyService = DisneyTransitService.shared
    @StateObject private var sunRailService = SunRailService.shared
    @ObservedObject private var staticStore = TransitStaticStore.shared

    // Camera & Map Tracking
    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792),
            span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
        )
    )
    @State private var mapLatitudeDelta: CLLocationDegrees = 0.04
    @State private var currentMapRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792),
        span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
    )
    @State private var followUserDuringLiveGuide = false
    @State private var isProgrammaticCameraUpdate = false

    // Persisted Route & Stop Filter Preferences (both toggles ON by default)
    @AppStorage("transit_hide_stops") private var hideStops = true
    @AppStorage("transit_show_only_selected_routes") private var showOnlySelectedRoutes = true
    @AppStorage("transit_selected_route_ids_csv") private var selectedRouteIdsCSV = ""
    @AppStorage("transit_route_sort_order") private var routeSortOrder: RouteSortOrder = .ascending

    // Top Banner & Mode Controls
    @State private var isShowingRoutePicker = false
    @State private var isShowingNearbyStops = false
    @State private var showSunRail = false
    @State private var focusedSunRailTrainId: String?
    @State private var showDisneyTransit = false
    @State private var hasAutoSwitchedToDisneyForLocation = false
    @State private var selectedDisneyMapModes: Set<DisneyTransitMode> = []
    @State private var routeSearchQuery = ""
    @State private var disneyBusSearchQuery = ""
    @State private var isShowingDisneyPlanner = false
    @State private var isShowingDisneyRouteDetails = false
    @State private var disneyFromPlaceId = "current"
    @State private var disneyToPlaceId = "epcot"
    @State private var selectedDisneyRoute: DisneyRouteSuggestion?

    // Destination & Route Planning
    @State private var destinationQuery = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var activeLocalSearch: MKLocalSearch?
    @State private var latestSearchToken = UUID()
    @State private var suppressNextQuerySearch = false
    @FocusState private var isDestinationFieldFocused: Bool
    @State private var lastDestinationDismissTapDate: Date = .distantPast
    @State private var destinationPlan: DestinationPlan?
    @State private var singleRouteOptions: [SingleRouteOption] = []
    @State private var combinedDisneyOptions: [CombinedDisneyOption] = []
    @State private var activeCombinedDisneyOption: CombinedDisneyOption?
    @State private var activeDestinationRouteId: String?
    @State private var showLymmoOnly = false

    // Stops & Live Vehicles
    @State private var selectedStop: BusStop?
    @State private var walkToDestStop: BusStop?
    @State private var liveBuses: [LiveBus] = []
    @State private var focusedBusId: String?
    @State private var lastBusTapTimestamp: Date = .distantPast
    @State private var lastBusRefreshDate: Date?

    // Walking Routes & Turn-by-Turn Guidance
    @State private var boardingWalkRoute: MKRoute?
    @State private var dropOffWalkRoute: MKRoute?
    @State private var boardingSteps: [WalkStepItem] = []
    @State private var dropOffSteps: [WalkStepItem] = []
    @State private var activeGuideLeg: WalkLeg?
    @State private var boardingStepIndex = 0
    @State private var dropOffStepIndex = 0
    @State private var showDropOffHandoffPrompt = false
    @State private var pendingDropOffStopSelection = false

    // Disney GPS Walking Guidance
    @State private var disneyBoardingWalkRoute: MKRoute?
    @State private var disneyBoardingSteps: [WalkStepItem] = []
    @State private var disneyWalkLegRoutes: [String: MKRoute] = [:]
    @State private var disneyWalkLegSteps: [String: [WalkStepItem]] = [:]
    @State private var activeDisneyWalkId: String?
    @State private var activeDisneyWalkTitle = ""
    @State private var disneyWalkStepIndex = 0
    @State private var completedDisneyWalkIds: Set<String> = []
    @State private var restoreDisneySheetAfterWalk = false

    // Sheet Restoration & Scroll Anchors
    @State private var isShowingDropOffStopPicker = false
    @State private var lastSheetStopBeforeGuide: BusStop?
    @State private var completedWalkLegs: Set<WalkLeg> = []
    @State private var pendingStopSheetScrollAnchor: String?

    private var selectedRouteIds: Set<String> {
        get {
            Set(
                selectedRouteIdsCSV
                    .split(separator: ",")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
        set {
            selectedRouteIdsCSV = newValue.sorted().joined(separator: ",")
        }
    }

    private var isLiveGuideActive: Bool {
        activeGuideLeg != nil || activeDisneyWalkId != nil
    }

    private var isUserInDisneyResort: Bool {
        guard let coord = locationManager.lastLocation?.coordinate else { return false }
        return disneyService.isInsideWDWResort(coord)
    }

    private var isDestinationOutsideDisney: Bool {
        guard let plan = destinationPlan else { return false }
        return !disneyService.isInsideWDWResort(plan.coordinate)
    }

    private var hasExplicitNonDisneySelection: Bool {
        !selectedRouteIds.isEmpty
            || activeDestinationRouteId != nil
            || isDestinationOutsideDisney
            || showSunRail
            || showLymmoOnly
    }

    private var isDisneyOnlyMode: Bool {
        isUserInDisneyResort && !hasExplicitNonDisneySelection
    }

    private var focusedSunRailTrain: SunRailTrain? {
        guard let id = focusedSunRailTrainId else { return nil }
        return sunRailService.activeTrains.first(where: { $0.id == id })
    }

    private func shortRouteLabel(for routeId: String) -> String {
        if let lymmoLabel = TransitStaticStore.shared.lymmoLineLabel(for: routeId) {
            return lymmoLabel
        }
        if let route = TransitStaticStore.shared.route(for: routeId) {
            return "LYNX \(route.shortName)"
        }
        return "Route \(routeId)"
    }

    private func busRouteNumberLabel(for bus: LiveBus) -> String {
        if let route = TransitStaticStore.shared.route(for: bus.routeId) {
            return route.shortName
        }
        return bus.routeId
    }

    private func highlightedLymmoText(_ source: String, baseColor: Color = .primary) -> Text {
        var attributed = AttributedString(source)
        attributed.foregroundColor = baseColor
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart...].range(of: "LYMMO", options: .caseInsensitive) {
            attributed[range].foregroundColor = .green
            searchStart = range.upperBound
        }
        return Text(attributed)
    }

    private var isLymmoContextActive: Bool {
        showLymmoOnly || routeIdsToDraw.contains { TransitStaticStore.shared.isLymmoRoute($0) }
    }

    private var activeRouteTitle: String? {
        let sortedIds = selectedRouteIds.sorted()
        if !sortedIds.isEmpty {
            if sortedIds.count <= 3 {
                return sortedIds.map { shortRouteLabel(for: $0) }.joined(separator: ", ")
            } else {
                return "\(sortedIds.count) Routes Selected"
            }
        }

        if let routeId = activeDestinationRouteId {
            return shortRouteLabel(for: routeId)
        }

        if isDisneyOnlyMode && !selectedDisneyMapModes.isEmpty {
            let ordered = DisneyTransitMode.allCases.filter { selectedDisneyMapModes.contains($0) }
            return ordered.map(\.rawValue).joined(separator: ", ")
        }

        return nil
    }

    private var routeIdsToDraw: [String] {
        if let bus = focusedBus {
            return [bus.routeId]
        }
        if !selectedRouteIds.isEmpty {
            return selectedRouteIds.sorted()
        }
        if let routeId = activeDestinationRouteId {
            return [routeId]
        }
        return []
    }

    private var visibleCombinedDisneyOptions: [CombinedDisneyOption] {
        guard showLymmoOnly else { return combinedDisneyOptions }
        return combinedDisneyOptions.filter {
            TransitStaticStore.shared.isLymmoRoute($0.lynxOption.routeId)
        }
    }

    private var visibleDestinationRouteOptions: [SingleRouteOption] {
        let base = showLymmoOnly
            ? singleRouteOptions.filter { TransitStaticStore.shared.isLymmoRoute($0.routeId) }
            : singleRouteOptions

        let combinedRouteIds = Set(visibleCombinedDisneyOptions.map(\.lynxOption.routeId))
        return base.filter { option in
            !(combinedRouteIds.contains(option.routeId) && option.walkFromDropOffMeters > 800)
        }
    }

    private var visibleStops: [BusStop] {
        if isDisneyOnlyMode {
            return []
        }

        var pinned: [BusStop] = []
        if let stop = selectedStop { pinned.append(stop) }
        if let dropOff = walkToDestStop, !pinned.contains(where: { $0.id == dropOff.id }) {
            pinned.append(dropOff)
        }

        if hideStops {
            return pinned
        }

        let candidateStops: [BusStop]
        if showOnlySelectedRoutes && !routeIdsToDraw.isEmpty {
            var combined: [String: BusStop] = [:]
            for routeId in routeIdsToDraw {
                for stop in TransitStaticStore.shared.stops(for: routeId) {
                    combined[stop.id] = stop
                }
            }
            candidateStops = Array(combined.values)
        } else if let routeId = activeDestinationRouteId {
            candidateStops = TransitStaticStore.shared.stops(for: routeId)
        } else {
            candidateStops = TransitStaticStore.shared.allStops
        }

        let filteredByLymmo = showLymmoOnly
            ? candidateStops.filter { TransitStaticStore.shared.stopServesLymmo($0.id) }
            : candidateStops

        let filtered = isLymmoContextActive
            ? filteredByLymmo
            : filteredByLymmo.filter { !TransitStaticStore.shared.isLymmoOnlyStop($0.id) }

        if mapLatitudeDelta > 0.08 && !showOnlySelectedRoutes && activeDestinationRouteId == nil {
            return Array(filtered.prefix(60))
        }
        return filtered
    }

    private var visibleLiveBuses: [LiveBus] {
        if isDisneyOnlyMode {
            return []
        }
        if let focused = focusedBus {
            return [focused]
        }
        return liveBuses.filter { bus in
            if showLymmoOnly && !TransitStaticStore.shared.isLymmoRoute(bus.routeId) {
                return false
            }
            if showOnlySelectedRoutes && !routeIdsToDraw.isEmpty {
                return routeIdsToDraw.contains(bus.routeId)
            }
            if let routeId = activeDestinationRouteId, selectedRouteIds.isEmpty {
                return bus.routeId == routeId
            }
            return true
        }
    }

    private var focusedBus: LiveBus? {
        guard let id = focusedBusId else { return nil }
        return liveBuses.first(where: { $0.id == id })
    }

    private var activeGuideTargetStop: BusStop? {
        guard let leg = activeGuideLeg else { return nil }
        switch leg {
        case .boarding:
            return lastSheetStopBeforeGuide ?? selectedStop
        case .dropOff:
            return walkToDestStop
        }
    }

    private var sortedRouteStopsForDropOff: [BusStop] {
        guard let routeId = activeDestinationRouteId else { return [] }
        let stops = TransitStaticStore.shared.stops(for: routeId)
        guard let plan = destinationPlan else { return stops }

        let destLoc = CLLocation(
            latitude: plan.coordinate.latitude,
            longitude: plan.coordinate.longitude
        )
        return stops.sorted { lhs, rhs in
            let dL = destLoc.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
            let dR = destLoc.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
            if abs(dL - dR) > 0.5 { return dL < dR }
            return lhs.id < rhs.id
        }
    }

    // MARK: - Body

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $cameraPosition) {
                UserAnnotation()
                transitMapContent
                walkingPolylinesContent
                sunRailMapContent
                disneyMapContent
                stopsMapContent
                busesMapContent
            }
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                currentMapRegion = context.region
                mapLatitudeDelta = context.region.span.latitudeDelta
                if isLiveGuideActive && !isProgrammaticCameraUpdate {
                    followUserDuringLiveGuide = false
                }
            }
            .onTapGesture {
                handleMainMapTap()
            }
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if focusedBusId == nil,
                       activeGuideLeg == nil,
                       !isDestinationFieldFocused,
                       Date().timeIntervalSince(lastBusTapTimestamp) > 0.25,
                       (destinationPlan != nil || activeDestinationRouteId != nil || !singleRouteOptions.isEmpty) {
                        clearDestinationState()
                    }
                }
            )
            .ignoresSafeArea()

            if (showDisneyTransit || isUserInDisneyResort) && focusedBus == nil && focusedSunRailTrain == nil {
                DisneyWhimsicalOverlayView()
                    .allowsHitTesting(false)
            }

            VStack(spacing: 10) {
                if let leg = activeGuideLeg {
                    liveGuidanceMapHUD(for: leg)
                } else if let disneyWalkId = activeDisneyWalkId {
                    disneyWalkGuidanceMapHUD(for: disneyWalkId)
                } else {
                    topControlBanner
                }

                Spacer()

                HStack {
                    Spacer()
                    mapZoomControls
                }

                if let bus = focusedBus {
                    focusedBusCard(for: bus)
                } else if let train = focusedSunRailTrain {
                    focusedSunRailTrainCard(for: train)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .onAppear {
            locationManager.requestWhenInUsePermission()
            if let currentLoc = locationManager.lastLocation {
                checkDisneyAutoSwitch(for: currentLoc)
            }
        }
        .task {
            async let gtfsRefresh: Void = TransitStaticStore.shared.refreshLiveGTFSIfNeeded()
            async let sunRailSync: Void = sunRailService.refreshScheduleIfNeeded()
            async let busPolling: Void = pollLiveBusesLoop()
            _ = await (gtfsRefresh, sunRailSync, busPolling)
        }
        .onChange(of: staticStore.gtfsVersion) { _, _ in
            LynxFeedService.shared.redecodeLatestVehiclePositions()
            liveBuses = LynxFeedService.shared.liveBuses
        }
        .onChange(of: selectedRouteIdsCSV) { _, _ in
            Task { await refreshLiveBuses() }
        }
        .onChange(of: activeDestinationRouteId) { _, _ in
            Task { await refreshLiveBuses() }
        }
        .onChange(of: showLymmoOnly) { _, _ in
            Task { await refreshLiveBuses() }
        }
        .onChange(of: locationManager.lastLocation) { _, newLocation in
            guard let newLocation else { return }
            checkDisneyAutoSwitch(for: newLocation)

            if isLiveGuideActive {
                advanceWalkStepIfNearTarget(userLocation: newLocation)

                if followUserDuringLiveGuide {
                    let targetDelta = min(mapLatitudeDelta, 0.006)
                    setLiveGuideCameraRegion(
                        center: newLocation.coordinate,
                        spanDelta: targetDelta,
                        duration: 0.35
                    )
                }
            }
        }
        .sheet(item: $selectedStop) { stop in
            stopDetailSheet(for: stop)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingRoutePicker) {
            routePickerSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingNearbyStops) {
            nearbyStopsSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingDropOffStopPicker) {
            dropOffStopPickerSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingDisneyPlanner) {
            disneyPlannerSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingDisneyRouteDetails) {
            if let route = selectedDisneyRoute {
                disneyRouteDetailSheet(for: route)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    // MARK: - Real-Time Bus Polling

    private func pollLiveBusesLoop() async {
        await refreshLiveBuses()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { break }
            await refreshLiveBuses()
        }
    }

    private func refreshLiveBuses() async {
        sunRailService.updateActiveTrains()
        await LynxFeedService.shared.refreshFeeds()
        guard !Task.isCancelled else { return }
        liveBuses = LynxFeedService.shared.liveBuses
        if let updated = LynxFeedService.shared.lastUpdated {
            lastBusRefreshDate = updated
        }
    }

    private var mapZoomControls: some View {
        VStack(spacing: 0) {
            Button {
                adjustMapZoom(scale: 0.55)
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Zoom in")

            Divider()
                .frame(width: 28)

            Button {
                adjustMapZoom(scale: 1.8)
            } label: {
                Image(systemName: "minus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Zoom out")
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
    }

    private func adjustMapZoom(scale: Double) {
        let minDelta: CLLocationDegrees = 0.0015
        let maxDelta: CLLocationDegrees = 1.5
        let newLatDelta = min(maxDelta, max(minDelta, currentMapRegion.span.latitudeDelta * scale))
        let newLonDelta = min(maxDelta, max(minDelta, currentMapRegion.span.longitudeDelta * scale))
        let updatedRegion = MKCoordinateRegion(
            center: currentMapRegion.center,
            span: MKCoordinateSpan(latitudeDelta: newLatDelta, longitudeDelta: newLonDelta)
        )
        currentMapRegion = updatedRegion
        mapLatitudeDelta = newLatDelta
        isProgrammaticCameraUpdate = true
        withAnimation(.easeInOut(duration: 0.25)) {
            cameraPosition = .region(updatedRegion)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            isProgrammaticCameraUpdate = false
        }
    }

    private func nearestStopsToUser(forRouteId routeId: String, limit: Int = 3) -> [(stop: BusStop, distanceMeters: Double)] {
        let anchor = locationManager.lastLocation
            ?? CLLocation(latitude: 28.5383, longitude: -81.3792)
        let routeStops = TransitStaticStore.shared.stops(for: routeId)
        let candidates = routeStops.isEmpty ? TransitStaticStore.shared.allStops : routeStops
        return Array(
            candidates
                .map {
                    (
                        stop: $0,
                        distanceMeters: anchor.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                    )
                }
                .sorted { lhs, rhs in
                    if abs(lhs.distanceMeters - rhs.distanceMeters) > 0.5 {
                        return lhs.distanceMeters < rhs.distanceMeters
                    }
                    return lhs.stop.id < rhs.stop.id
                }
                .prefix(limit)
        )
    }

    private func focusedBusCard(for bus: LiveBus) -> some View {
        let isLymmo = TransitStaticStore.shared.isLymmoRoute(bus.routeId)
        let upcomingStops = TransitStaticStore.shared.upcomingStops(for: bus, limit: 5)
        let nearestStops = nearestStopsToUser(forRouteId: bus.routeId, limit: 3)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: isLymmo ? "tram.fill" : "bus.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(isLymmo ? Color.green : Color.lynxPink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(shortRouteLabel(for: bus.routeId))
                        .font(.subheadline.weight(.bold))
                    if let updated = lastBusRefreshDate {
                        Text("Updated \(updated.formatted(.relative(presentation: .named)))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    setLiveGuideCameraRegion(center: bus.coordinate, spanDelta: 0.012, duration: 0.35)
                } label: {
                    Image(systemName: "scope")
                        .font(.body.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    focusedBusId = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Upcoming Stops")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)

                if upcomingStops.isEmpty {
                    Text("No upcoming stops available for this trip.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(upcomingStops.enumerated()), id: \.element.id) { index, stop in
                        HStack(spacing: 8) {
                            Text("\(index + 1)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(isLymmo ? Color.green : Color.lynxPink, in: Circle())

                            Text(stop.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Nearest Stops to You")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)

                if nearestStops.isEmpty {
                    Text("No nearby stops found for this route.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(nearestStops, id: \.stop.id) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: "mappin.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(isLymmo ? Color.green : Color.lynxPink)

                            Text(entry.stop.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()

                            Text(String(format: "%.2f mi", entry.distanceMeters / 1609.344))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
        .contentShape(Rectangle())
        .onTapGesture {}
    }

    private func focusedSunRailTrainCard(for train: SunRailTrain) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "tram.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.purple, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("SunRail \(train.trainNumber) • \(train.headsign)")
                        .font(.subheadline.weight(.bold))
                    Text("Next: \(train.nextStationName) at \(train.nextArrivalText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Schedule-tracked position (no public SunRail GPS feed)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    setLiveGuideCameraRegion(center: train.coordinate, spanDelta: 0.03, duration: 0.35)
                } label: {
                    Image(systemName: "scope")
                        .font(.body.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    focusedSunRailTrainId = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !train.upcomingStations.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Upcoming Stations")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)

                    ForEach(Array(train.upcomingStations.enumerated()), id: \.element.id) { index, stop in
                        HStack(spacing: 8) {
                            Text("\(index + 1)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Color.purple, in: Circle())

                            Text(stop.stationName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()

                            Text(stop.scheduledTimeText)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
        .contentShape(Rectangle())
        .onTapGesture {}
    }

    // MARK: - Modular @MapContentBuilder Sub-Builders

    @MapContentBuilder
    private var transitMapContent: some MapContent {
        ForEach(routeIdsToDraw, id: \.self) { routeId in
            let shapes = TransitStaticStore.shared.shapes(for: routeId)
            let isLymmo = TransitStaticStore.shared.isLymmoRoute(routeId)
            ForEach(Array(shapes.enumerated()), id: \.offset) { _, coords in
                MapPolyline(coordinates: coords)
                    .stroke(isLymmo ? Color.green : Color.lynxPink, lineWidth: isLymmo ? 5 : 4)
            }
        }

        if let plan = destinationPlan {
            Annotation(plan.title, coordinate: plan.coordinate) {
                VStack(spacing: 3) {
                    Image(systemName: "flag.checkered.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, .indigo)
                        .shadow(radius: 3)
                    Text(plan.title)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.regularMaterial, in: Capsule())
                        .lineLimit(1)
                }
            }
        }
    }

    @MapContentBuilder
    private var walkingPolylinesContent: some MapContent {
        if let boardingRoute = boardingWalkRoute {
            MapPolyline(boardingRoute.polyline)
                .stroke(
                    Color.orange,
                    style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.5, 9])
                )
        }

        if let dropOffRoute = dropOffWalkRoute {
            MapPolyline(dropOffRoute.polyline)
                .stroke(
                    Color.teal,
                    style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.5, 9])
                )
        }

        if let disneyBoardingRoute = disneyBoardingWalkRoute {
            MapPolyline(disneyBoardingRoute.polyline)
                .stroke(
                    Color.orange,
                    style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.5, 9])
                )
        }

        ForEach(Array(disneyWalkLegRoutes.keys.sorted()), id: \.self) { legId in
            if let walkRoute = disneyWalkLegRoutes[legId] {
                MapPolyline(walkRoute.polyline)
                    .stroke(
                        Color.orange,
                        style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [0.5, 9])
                    )
            }
        }
    }

    @MapContentBuilder
    private var sunRailMapContent: some MapContent {
        if showSunRail && !isDisneyOnlyMode {
            ForEach(Array(TransitStaticStore.shared.sunRailShapeCoordinates.enumerated()), id: \.offset) { _, coords in
                MapPolyline(coordinates: coords)
                    .stroke(Color.purple.opacity(0.78), lineWidth: 4)
            }

            ForEach(TransitStaticStore.shared.sunRailStops) { station in
                Annotation(station.name, coordinate: station.coordinate) {
                    ZStack {
                        Circle()
                            .fill(Color.purple)
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        Image(systemName: "tram.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .shadow(radius: 2)
                }
            }

            ForEach(sunRailService.activeTrains) { train in
                Annotation("", coordinate: train.coordinate) {
                    VStack(spacing: 2) {
                        TopDownSunRailTrainIconView(bearing: train.bearing)

                        Text(train.trainNumber)
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.purple, in: Capsule())
                            .overlay(Capsule().stroke(.white, lineWidth: 1))
                    }
                    .onTapGesture {
                        lastBusTapTimestamp = Date()
                        focusedBusId = nil
                        focusedSunRailTrainId = train.id
                    }
                }
            }
        }
    }

    @MapContentBuilder
    private var disneyMapContent: some MapContent {
        if showDisneyTransit || !selectedDisneyMapModes.isEmpty {
            let hasHighlightedMode = !selectedDisneyMapModes.isEmpty

            ForEach(disneyService.mapLines) { line in
                let isModeSelected = selectedDisneyMapModes.contains(line.mode)
                let baseOpacity: Double = {
                    if selectedDisneyRoute != nil { return 0.28 }
                    if hasHighlightedMode { return isModeSelected ? 1.0 : 0.18 }
                    return 0.92
                }()
                let innerWidth: CGFloat = isModeSelected ? 6 : 4
                let borderColor: Color = line.mode == .skyliner
                    ? Color(white: 0.12).opacity(baseOpacity)
                    : Color.white.opacity(baseOpacity)

                if isModeSelected {
                    MapPolyline(coordinates: line.coordinates)
                        .stroke(
                            line.mode.color.opacity(0.35),
                            style: StrokeStyle(
                                lineWidth: innerWidth + 8,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }

                // Contrasting outer border so paths stand out clearly over land and water
                MapPolyline(coordinates: line.coordinates)
                    .stroke(
                        borderColor,
                        style: StrokeStyle(
                            lineWidth: innerWidth + 3.5,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )

                MapPolyline(coordinates: line.coordinates)
                    .stroke(
                        line.mode.color.opacity(baseOpacity),
                        style: StrokeStyle(
                            lineWidth: innerWidth,
                            lineCap: .round,
                            lineJoin: .round,
                            dash: (!isModeSelected && line.mode == .watercraft) ? [7, 5] : []
                        )
                    )
            }

            ForEach(disneyService.places) { place in
                let servesSelectedMode = !selectedDisneyMapModes.isEmpty
                    && place.availableModes.contains(where: { selectedDisneyMapModes.contains($0) })
                let pinOpacity: Double = (!selectedDisneyMapModes.isEmpty && !servesSelectedMode) ? 0.35 : 1.0

                Annotation(place.shortName, coordinate: place.coordinate) {
                    Button {
                        openDisneyPlanner(to: place)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(place.category == .park ? DisneyTransitMode.monorail.color : (place.availableModes.contains(.skyliner) ? DisneyTransitMode.skyliner.color : DisneyTransitMode.watercraft.color))
                                .frame(width: (place.category == .park || servesSelectedMode) ? 26 : 20, height: (place.category == .park || servesSelectedMode) ? 26 : 20)
                                .overlay(Circle().stroke(.white, lineWidth: servesSelectedMode ? 2.2 : 1.8))

                            Image(systemName: place.category == .park ? "sparkles" : (place.availableModes.first?.symbolName ?? "mappin"))
                                .font(.system(size: (place.category == .park || servesSelectedMode) ? 11 : 9, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .opacity(pinOpacity)
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        if let route = selectedDisneyRoute {
            ForEach(route.legs) { leg in
                if leg.mode != .walk || disneyWalkLegRoutes[leg.id] == nil {
                    let legBorderColor: Color = leg.mode == .skyliner ? Color(white: 0.12) : .white

                    MapPolyline(coordinates: [leg.fromCoordinate, leg.toCoordinate])
                        .stroke(
                            legBorderColor.opacity(0.95),
                            style: StrokeStyle(
                                lineWidth: 8.5,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )

                    MapPolyline(coordinates: [leg.fromCoordinate, leg.toCoordinate])
                        .stroke(
                            leg.mode.color,
                            style: StrokeStyle(
                                lineWidth: 5,
                                lineCap: .round,
                                lineJoin: .round,
                                dash: leg.mode == .walk ? [2, 7] : []
                            )
                        )
                }
            }

            if !showDisneyTransit {
                ForEach(route.legs) { leg in
                    Annotation(leg.fromName, coordinate: leg.fromCoordinate) {
                        Image(systemName: leg.mode.symbolName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(leg.mode.color, in: Circle())
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                            .shadow(radius: 2)
                    }
                }
                if let lastLeg = route.legs.last {
                    Annotation(lastLeg.toName, coordinate: lastLeg.toCoordinate) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color.indigo, in: Circle())
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                            .shadow(radius: 2)
                    }
                }
            }
        }
    }

    @MapContentBuilder
    private var stopsMapContent: some MapContent {
        ForEach(visibleStops) { stop in
            let isSelected = selectedStop?.id == stop.id
            let isDropOff = walkToDestStop?.id == stop.id
            let isLymmoStop = isLymmoContextActive && TransitStaticStore.shared.stopServesLymmo(stop.id)

            Annotation(stop.name, coordinate: stop.coordinate) {
                if isDropOff {
                    DropOffStopMarkerView(stopName: stop.name)
                } else {
                    TransitStopPinView(
                        stopName: stop.name,
                        isLymmo: isLymmoStop,
                        isSelected: isSelected
                    )
                    .onTapGesture {
                        focusedBusId = nil
                        selectedStop = stop
                    }
                }
            }
        }
    }

    @MapContentBuilder
    private var busesMapContent: some MapContent {
        ForEach(visibleLiveBuses) { bus in
            let isLymmo = TransitStaticStore.shared.isLymmoRoute(bus.routeId)
            Annotation("", coordinate: bus.coordinate) {
                VStack(spacing: 2) {
                    TopDownBusIconView(isLymmo: isLymmo, bearing: bus.bearing)

                    if isLymmo {
                        Text("FREE")
                            .font(.system(size: 8, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.green, in: Capsule())
                    } else {
                        Text(busRouteNumberLabel(for: bus))
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.lynxPink, in: Capsule())
                            .overlay(Capsule().stroke(.white, lineWidth: 1))
                    }
                }
                .onTapGesture {
                    lastBusTapTimestamp = Date()
                    focusedBusId = bus.id
                }
            }
        }
    }

    // MARK: - Top Control Banner

    private var topControlBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)

                    TextField("Where to?", text: $destinationQuery)
                        .textFieldStyle(.plain)
                        .focused($isDestinationFieldFocused)
                        .submitLabel(.search)
                        .onSubmit {
                            searchDestinations()
                        }
                        .onChange(of: destinationQuery) { _, newValue in
                            if suppressNextQuerySearch {
                                suppressNextQuerySearch = false
                                return
                            }
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                activeLocalSearch?.cancel()
                                searchResults = []
                                searchCompleter.clear()
                            } else {
                                searchResults = []
                                searchCompleter.updateQuery(trimmed, near: searchAnchorCoordinate)
                            }
                        }

                    if !destinationQuery.isEmpty || destinationPlan != nil {
                        Button {
                            clearDestinationState()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear destination")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )

                Button {
                    centerOnCurrentLocation()
                } label: {
                    Image(systemName: "location.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.blue)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Center on my location")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        isShowingRoutePicker = true
                    } label: {
                        Label {
                            Text(activeRouteTitle ?? "Select a Route")
                                .lineLimit(1)
                        } icon: {
                            Image(systemName: "bus")
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if !isDisneyOnlyMode {
                        Button {
                            isShowingNearbyStops = true
                        } label: {
                            Label("Nearby Stops", systemImage: "mappin.and.ellipse")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Toggle(isOn: $showLymmoOnly) {
                            HStack(spacing: 4) {
                                Image(systemName: "tram.fill")
                                    .font(.caption2.weight(.bold))
                                Text("LYMMO (Free)")
                                    .font(.caption2.weight(.bold))
                            }
                        }
                        .toggleStyle(.button)
                        .buttonStyle(.bordered)
                        .tint(.green)
                        .controlSize(.small)
                        .accessibilityLabel("Show only free LYMMO routes")

                        Button {
                            toggleSunRailMode()
                        } label: {
                            Label("SunRail", systemImage: "tram.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(showSunRail ? .white : .purple)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    showSunRail ? Color.purple : Color.purple.opacity(0.14),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        toggleDisneyTransitMode()
                    } label: {
                        Label(isDisneyOnlyMode ? "Disney Resort" : "Disney", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle((showDisneyTransit || isDisneyOnlyMode) ? .white : .indigo)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                (showDisneyTransit || isDisneyOnlyMode) ? Color.indigo : Color.indigo.opacity(0.14),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            if showSunRail && !isDisneyOnlyMode {
                HStack(spacing: 8) {
                    Image(systemName: "tram.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.purple)
                    Text(sunRailService.activeTrains.isEmpty
                         ? "SunRail • Weekday service (0 trains active now)"
                         : "SunRail • \(sunRailService.activeTrains.count) active train\(sunRailService.activeTrains.count == 1 ? "" : "s") (schedule-tracked)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if showDisneyTransit || isDisneyOnlyMode {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [.indigo, .purple, .cyan],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 28, height: 28)
                        Image(systemName: "wand.and.stars")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.yellow)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(selectedDisneyRoute?.title ?? (isUserInDisneyResort ? "✨ Walt Disney World Magic Mode" : "Disney Resort Transit"))
                            .font(.caption.weight(.bold))
                            .lineLimit(1)
                        Text(selectedDisneyRoute?.operatingStatusText ?? "Monorail · Skyliner · Boats · Resort Buses")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if selectedDisneyRoute != nil && activeCombinedDisneyOption == nil {
                        Button("Directions") {
                            isShowingDisneyRouteDetails = true
                        }
                        .font(.caption2.weight(.bold))
                        .buttonStyle(.bordered)
                        .tint(.indigo)
                        .controlSize(.mini)

                        Button("Clear") {
                            clearDisneyRouteSelection()
                        }
                        .font(.caption2.weight(.bold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Button(selectedDisneyRoute == nil ? "Plan Ride" : "Change") {
                        Task { await disneyService.refreshLiveSchedulesIfNeeded() }
                        isShowingDisneyPlanner = true
                    }
                    .font(.caption2.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    LinearGradient(
                        colors: [Color.indigo.opacity(0.24), Color.purple.opacity(0.18), Color.cyan.opacity(0.16)],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [.yellow.opacity(0.55), .indigo.opacity(0.6), .cyan.opacity(0.55)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.4
                        )
                )
            }

            if !searchResults.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(searchResults.prefix(5), id: \.self) { item in
                        Button {
                            selectDestinationMapItem(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name ?? "Destination")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let title = item.placemark.title {
                                    Text(title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if !searchCompleter.completions.isEmpty && isDestinationFieldFocused {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(searchCompleter.completions.prefix(5).enumerated()), id: \.offset) { _, completion in
                        Button {
                            selectSearchCompletion(completion)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(completion.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if !completion.subtitle.isEmpty {
                                    Text(completion.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        Divider()
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if destinationPlan != nil || !singleRouteOptions.isEmpty || !combinedDisneyOptions.isEmpty {
                let matchedDisneyPlace = destinationPlan.flatMap {
                    disneyService.matchingPlace(title: $0.title, coordinate: $0.coordinate)
                }
                let inDisneySuggestions: [DisneyRouteSuggestion] = {
                    guard isUserInDisneyResort, let disneyDest = matchedDisneyPlace else { return [] }
                    let originId = resolvedDisneyFromPlace.id
                    return disneyService.routes(from: originId, to: disneyDest.id)
                }()

                VStack(alignment: .leading, spacing: 8) {
                    Text(showLymmoOnly ? "LYMMO Free Routes" : (!inDisneySuggestions.isEmpty ? "Disney Route Options" : "Route Options"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if visibleDestinationRouteOptions.isEmpty && visibleCombinedDisneyOptions.isEmpty && matchedDisneyPlace == nil {
                        HStack {
                            Text("No direct LYMMO free route reaches this stop.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Show All") {
                                showLymmoOnly = false
                            }
                            .font(.caption.weight(.bold))
                        }
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(inDisneySuggestions) { suggestion in
                                    Button {
                                        selectDisneyRouteOnMap(suggestion)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 5) {
                                                Image(systemName: suggestion.primaryMode.symbolName)
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(suggestion.primaryMode.color)
                                                Text(suggestion.title)
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.primary)
                                                Text(formatDuration(minutes: suggestion.totalMinutes))
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.indigo)
                                            }
                                            Text(suggestion.legs.count == 1 ? suggestion.legs[0].frequencyText : "\(suggestion.legs.count - 1) transfer · \(suggestion.operatingStatusText)")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(
                                            Color.indigo.opacity(selectedDisneyRoute?.id == suggestion.id ? 0.24 : 0.12),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(
                                                    Color.indigo.opacity(selectedDisneyRoute?.id == suggestion.id ? 0.95 : 0.45),
                                                    lineWidth: selectedDisneyRoute?.id == suggestion.id ? 2 : 1
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }

                                ForEach(visibleCombinedDisneyOptions) { combined in
                                    combinedDisneyOptionPill(combined)
                                }

                                ForEach(visibleDestinationRouteOptions) { option in
                                    routeOptionPill(option)
                                }

                                if let disneyDest = matchedDisneyPlace {
                                    Button {
                                        openDisneyPlanner(to: disneyDest)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 5) {
                                                Image(systemName: "sparkles")
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(.indigo)
                                                Text("Disney Transit")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.primary)
                                            }
                                            Text("All Parks & Resorts")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(Color.indigo.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(Color.indigo.opacity(0.55), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func formatDuration(minutes: Int) -> String {
        let clamped = max(1, minutes)
        if clamped < 60 {
            return "\(clamped) min"
        }
        let hours = clamped / 60
        let remainingMinutes = clamped % 60
        if remainingMinutes == 0 {
            return "\(hours) hr"
        }
        return "\(hours) hr \(remainingMinutes) min"
    }

    private func estimatedWalkMinutes(for option: SingleRouteOption) -> Int {
        let totalWalkMeters = option.walkToStopMeters + option.walkFromDropOffMeters
        return max(1, Int((totalWalkMeters / (1.35 * 60.0)).rounded()))
    }

    private func estimatedRideMinutes(for option: SingleRouteOption) -> Int {
        let stops = TransitStaticStore.shared.stops(for: option.routeId)
        let userLoc = locationManager.lastLocation
            ?? CLLocation(latitude: 28.5383, longitude: -81.3792)

        let boardingStop = stops.min { lhs, rhs in
            let dL = userLoc.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
            let dR = userLoc.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
            return dL < dR
        }

        let dropOffStop: BusStop? = {
            if let plan = destinationPlan {
                let destLoc = CLLocation(latitude: plan.coordinate.latitude, longitude: plan.coordinate.longitude)
                return stops.min { lhs, rhs in
                    let dL = destLoc.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
                    let dR = destLoc.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
                    return dL < dR
                }
            }
            return stops.last
        }()

        if let board = boardingStop, let drop = dropOffStop,
           let scheduledMinutes = TransitStaticStore.shared.estimatedRideMinutes(
               routeId: option.routeId,
               fromStop: board,
               toStop: drop
           ) {
            return scheduledMinutes
        }

        let rideMeters: Double
        if let board = boardingStop, let drop = dropOffStop {
            let boardLoc = CLLocation(latitude: board.latitude, longitude: board.longitude)
            let dropLoc = CLLocation(latitude: drop.latitude, longitude: drop.longitude)
            rideMeters = max(400, boardLoc.distance(from: dropLoc))
        } else {
            rideMeters = 1200
        }

        let metersPerMinute = 9.0 * 60.0
        return max(2, Int((rideMeters / metersPerMinute).rounded()))
    }

    private func combinedDisneyOptionPill(_ option: CombinedDisneyOption) -> some View {
        let isSelected = activeCombinedDisneyOption?.id == option.id
        let disneyMode = option.disneyRoute.primaryMode

        return Button {
            selectCombinedDisneyOption(option)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text("LYNX \(option.lynxOption.routeShortName)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)

                    Image(systemName: disneyMode.symbolName)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(disneyMode.color)

                    Text(disneyMode.rawValue)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)

                    Text(formatDuration(minutes: option.totalMinutes))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.indigo)
                }

                Text("Via \(option.transferHub.shortName) · \(formatDuration(minutes: option.lynxRideMinutes)) bus · \(formatDuration(minutes: option.disneyRoute.totalMinutes)) Disney")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Color.indigo.opacity(isSelected ? 0.22 : 0.10),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.indigo.opacity(isSelected ? 0.95 : 0.42), lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func routeOptionPill(_ option: SingleRouteOption) -> some View {
        let isLymmo = TransitStaticStore.shared.isLymmoRoute(option.routeId)
        let isSelected = activeDestinationRouteId == option.routeId && activeCombinedDisneyOption == nil
        let rideMins = estimatedRideMinutes(for: option)
        let walkMins = estimatedWalkMinutes(for: option)
        let totalMins = rideMins + walkMins

        return Button {
            selectSingleRouteOption(option)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if isLymmo {
                        Text(TransitStaticStore.shared.lymmoLineLabel(for: option.routeId) ?? "LYMMO")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)

                        Text("FREE")
                            .font(.system(size: 9, weight: .black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.green, in: Capsule())
                    } else {
                        Text("LYNX \(option.routeShortName)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                    }

                    Text(formatDuration(minutes: totalMins))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(isLymmo ? Color.green : Color.lynxPink)
                }

                Text("\(formatDuration(minutes: rideMins)) ride · \(formatDuration(minutes: walkMins)) walk")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                isLymmo
                    ? Color.green.opacity(isSelected ? 0.24 : 0.12)
                    : Color.lynxPink.opacity(isSelected ? 0.22 : 0.10),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        isLymmo ? Color.green : Color.lynxPink.opacity(isSelected ? 0.9 : 0.38),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Live Guidance HUD

    private func disneyWalkGuidanceMapHUD(for walkId: String) -> some View {
        let legSteps = disneySteps(for: walkId)
        let safeIdx = min(max(0, disneyWalkStepIndex), max(0, legSteps.count - 1))
        let currentStep = legSteps.indices.contains(safeIdx) ? legSteps[safeIdx] : nil
        let isFinalStep = safeIdx >= max(0, legSteps.count - 1)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(activeDisneyWalkTitle.isEmpty ? "DISNEY WALK" : activeDisneyWalkTitle.uppercased())
                    .font(.caption2.weight(.black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.indigo, in: Capsule())

                if !legSteps.isEmpty {
                    Text("Step \(safeIdx + 1) of \(legSteps.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    recenterDisneyWalkOnUserLocation(for: walkId)
                } label: {
                    Image(systemName: "location.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(followUserDuringLiveGuide ? .white : .blue)
                        .frame(width: 32, height: 32)
                        .background(
                            followUserDuringLiveGuide ? Color.blue : Color.blue.opacity(0.15),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
            }

            if let step = currentStep {
                Text(step.instruction)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Follow the highlighted path toward your Disney transit stop.")
                    .font(.headline)
            }

            HStack(spacing: 10) {
                Button("End Guide") {
                    stopDisneyWalkGuide(completed: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if isFinalStep {
                    Button("Finish Walk") {
                        stopDisneyWalkGuide(completed: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                } else {
                    Button("Next Step") {
                        let total = legSteps.count
                        if total > 0 {
                            disneyWalkStepIndex = min(total - 1, disneyWalkStepIndex + 1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    private func liveGuidanceMapHUD(for leg: WalkLeg) -> some View {
        let legSteps = steps(for: leg)
        let currentIdx = (leg == .boarding) ? boardingStepIndex : dropOffStepIndex
        let safeIdx = min(max(0, currentIdx), max(0, legSteps.count - 1))
        let currentStep = legSteps.indices.contains(safeIdx) ? legSteps[safeIdx] : nil
        let isFinalStep = safeIdx >= max(0, legSteps.count - 1)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(leg == .boarding ? "WALK TO STOP" : "WALK TO DESTINATION")
                    .font(.caption2.weight(.black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(leg == .boarding ? Color.orange : Color.teal, in: Capsule())

                if !legSteps.isEmpty {
                    Text("Step \(safeIdx + 1) of \(legSteps.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    recenterLiveGuideOnUserLocation(for: leg)
                } label: {
                    Image(systemName: "location.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(followUserDuringLiveGuide ? .white : .blue)
                        .frame(width: 32, height: 32)
                        .background(
                            followUserDuringLiveGuide ? Color.blue : Color.blue.opacity(0.15),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Recenter map on current location")
            }

            if let step = currentStep {
                Text(step.instruction)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(leg == .boarding ? "Head toward your boarding stop." : "Head toward your destination.")
                    .font(.headline)
            }

            if let dropOff = walkToDestStop {
                HStack(spacing: 6) {
                    Button {
                        focusCameraOnDropOffStop()
                    } label: {
                        HStack(spacing: 6) {
                            Text("DROP OFF")
                                .font(.system(size: 10, weight: .black))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple, in: Capsule())

                            Text(dropOff.name)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()

                            Image(systemName: "scope")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.purple)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button("Change") {
                        isShowingDropOffStopPicker = true
                    }
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.purple.opacity(0.16), in: Capsule())
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.purple.opacity(0.55), lineWidth: 1)
                )
            }

            HStack(spacing: 10) {
                Button("End Guide") {
                    stopWalkGuide(completed: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if isFinalStep {
                    Button("Finish Walk") {
                        stopWalkGuide(completed: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                } else {
                    Button("Next Step") {
                        advanceStepManually(for: leg)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    // MARK: - Stop Detail Sheet

    private func stopDetailSheet(for stop: BusStop) -> some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let routeId = activeDestinationRouteId {
                            let isLymmo = TransitStaticStore.shared.isLymmoRoute(routeId)
                            HStack(spacing: 8) {
                                Image(systemName: isLymmo ? "checkmark.seal.fill" : "bus.fill")
                                    .foregroundStyle(isLymmo ? .green : .blue)
                                Text(isLymmo ? "LYMMO Circulator • Free Ride (No Fare)" : "Standard LYNX Bus • Regular Fare")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(isLymmo ? .green : .primary)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                (isLymmo ? Color.green : Color.blue).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }

                        if let notice = TransitStaticStore.shared.lastBusWithinSixHours(
                            stopId: stop.id,
                            routeId: activeDestinationRouteId
                        ) {
                            HStack(spacing: 8) {
                                Image(systemName: "clock.badge.exclamationmark.fill")
                                    .foregroundStyle(.orange)
                                Text("Last bus of the day departs at \(notice.formattedTime) (in \(formatDuration(minutes: notice.minutesUntilDeparture)))")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.primary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        // Leg 1: Walk to Boarding Stop
                        VStack(alignment: .leading, spacing: 8) {
                            if completedWalkLegs.contains(.boarding) {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("Walk to Boarding Stop — Completed")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                            } else {
                                HStack {
                                    Label("Walk to Boarding Stop", systemImage: "figure.walk")
                                        .font(.headline)
                                    Spacer()
                                    Button("Start") {
                                        startWalkGuide(for: .boarding)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                    .controlSize(.small)
                                }

                                ForEach(Array(boardingSteps.enumerated()), id: \.element.id) { idx, step in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text("\(idx + 1).")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.orange)
                                        Text(step.instruction)
                                            .font(.subheadline)
                                    }
                                }
                            }
                        }
                        .id("boardingLegAnchor")

                        Divider()

                        // Leg 2: Drop-Off / Transfer Stop Card + Walk or Disney Transit
                        VStack(alignment: .leading, spacing: 10) {
                            if let combined = activeCombinedDisneyOption {
                                HStack(spacing: 8) {
                                    Button {
                                        focusCameraOnDropOffStop()
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text("TRANSFER AT \(combined.transferHub.shortName.uppercased())")
                                                    .font(.caption2.weight(.black))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(Color.purple, in: Capsule())

                                                Text("~\(formatDuration(minutes: combined.lynxRideMinutes)) on LYNX \(combined.lynxOption.routeShortName)")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.purple)
                                            }

                                            Text("Get off at \(combined.transferStop.name)")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(10)
                                .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.purple.opacity(0.55), lineWidth: 1.2)
                                )

                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Label("Disney Transit to \(combined.destinationPlace.shortName)", systemImage: "sparkles")
                                            .font(.headline)
                                            .foregroundStyle(.indigo)
                                        Spacer()
                                        Button("Options") {
                                            disneyFromPlaceId = combined.transferHub.id
                                            disneyToPlaceId = combined.destinationPlace.id
                                            selectedStop = nil
                                            isShowingDisneyPlanner = true
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(.indigo)
                                        .controlSize(.small)
                                    }

                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(combined.disneyRoute.isOperatingNow ? Color.green : Color.orange)
                                            .frame(width: 7, height: 7)
                                        Text(combined.disneyRoute.operatingStatusText)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }

                                    ForEach(combined.disneyRoute.legs) { leg in
                                        HStack(alignment: .top, spacing: 8) {
                                            Image(systemName: leg.mode.symbolName)
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 24, height: 24)
                                                .background(leg.mode.color, in: Circle())

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text("\(leg.lineName): \(leg.fromName) → \(leg.toName)")
                                                    .font(.subheadline.weight(.semibold))
                                                Text("\(formatDuration(minutes: leg.estimatedMinutes)) · \(leg.frequencyText)\(leg.notes.map { " · \($0)" } ?? "")")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                                .padding(10)
                                .background(Color.indigo.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Color.indigo.opacity(0.45), lineWidth: 1)
                                )
                            } else {
                                if let dropStop = walkToDestStop {
                                    HStack(spacing: 8) {
                                        Button {
                                            focusCameraOnDropOffStop()
                                        } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                HStack(spacing: 6) {
                                                    Text("DROP-OFF STOP")
                                                        .font(.caption2.weight(.black))
                                                        .foregroundStyle(.white)
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 3)
                                                        .background(Color.purple, in: Capsule())

                                                    Text("Get off bus here")
                                                        .font(.caption.weight(.semibold))
                                                        .foregroundStyle(.purple)
                                                }

                                                Text(dropStop.name)
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(2)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            isShowingDropOffStopPicker = true
                                        } label: {
                                            Label("Change Stop", systemImage: "arrow.triangle.2.circlepath")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.purple)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 7)
                                                .background(Color.purple.opacity(0.14), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(10)
                                    .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(Color.purple.opacity(0.55), lineWidth: 1.2)
                                    )
                                }

                                if destinationPlan != nil {
                                    if completedWalkLegs.contains(.dropOff) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.green)
                                            Text("Walk to Destination — Completed")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                    } else {
                                        HStack {
                                            Label("Walk to Destination", systemImage: "figure.walk")
                                                .font(.headline)
                                            Spacer()
                                            Button("Start") {
                                                startWalkGuide(for: .dropOff)
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .tint(.teal)
                                            .controlSize(.small)
                                        }

                                        ForEach(Array(dropOffSteps.enumerated()), id: \.element.id) { idx, step in
                                            HStack(alignment: .top, spacing: 8) {
                                                Text("\(idx + 1).")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.teal)
                                                Text(step.instruction)
                                                    .font(.subheadline)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .id("dropOffLegAnchor")
                    }
                    .padding()
                }
                .onAppear {
                    scrollToPendingLegIfNeeded(with: proxy)
                }
                .onChange(of: pendingStopSheetScrollAnchor) { _, _ in
                    scrollToPendingLegIfNeeded(with: proxy)
                }
            }
            .navigationTitle(stop.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        selectedStop = nil
                    }
                }
            }
        }
    }

    // MARK: - Route Picker, Nearby Stops & Drop-Off Picker Sheets

    private func toggleRouteSelection(_ routeId: String) {
        var updated = selectedRouteIds
        if updated.contains(routeId) {
            updated.remove(routeId)
        } else {
            updated.insert(routeId)
        }
        $selectedRouteIdsCSV.wrappedValue = updated.sorted().joined(separator: ",")

        if let currentActive = activeDestinationRouteId, !updated.contains(currentActive) {
            activeDestinationRouteId = updated.sorted().first
        } else if activeDestinationRouteId == nil {
            activeDestinationRouteId = updated.sorted().first
        }
    }

    private func clearAllSelectedRoutes() {
        $selectedRouteIdsCSV.wrappedValue = ""
        if destinationPlan == nil {
            activeDestinationRouteId = nil
            walkToDestStop = nil
        }
    }

    private static func numericSortKey(for route: TransitRoute) -> (hasNumber: Int, number: Int, suffix: String, id: String) {
        let trimmed = route.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitPrefix = trimmed.prefix(while: \.isNumber)
        if let number = Int(digitPrefix) {
            let suffix = String(trimmed.dropFirst(digitPrefix.count)).uppercased()
            return (0, number, suffix, route.id)
        }
        return (1, Int.max, trimmed.uppercased(), route.id)
    }

    private func routePickerEntries() -> [(route: TransitRoute, nearestMeters: Double?)] {
        let allRoutes = TransitStaticStore.shared.routes

        switch routeSortOrder {
        case .ascending:
            return allRoutes
                .sorted { Self.numericSortKey(for: $0) < Self.numericSortKey(for: $1) }
                .map { ($0, nil) }

        case .descending:
            return allRoutes
                .sorted { lhs, rhs in
                    let kL = Self.numericSortKey(for: lhs)
                    let kR = Self.numericSortKey(for: rhs)
                    if kL.hasNumber != kR.hasNumber {
                        return kL.hasNumber < kR.hasNumber
                    }
                    if kL.number != kR.number {
                        return kL.number > kR.number
                    }
                    if kL.suffix != kR.suffix {
                        return kL.suffix > kR.suffix
                    }
                    return kL.id > kR.id
                }
                .map { ($0, nil) }

        case .nearest:
            let anchor = locationManager.lastLocation
                ?? CLLocation(latitude: 28.5383, longitude: -81.3792)
            let withDistances: [(route: TransitRoute, nearestMeters: Double)] = allRoutes.map { route in
                let minDistance = TransitStaticStore.shared.stops(for: route.id)
                    .map { anchor.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) }
                    .min() ?? .greatestFiniteMagnitude
                return (route, minDistance)
            }
            return withDistances
                .sorted { lhs, rhs in
                    if abs(lhs.nearestMeters - rhs.nearestMeters) > 0.5 {
                        return lhs.nearestMeters < rhs.nearestMeters
                    }
                    return Self.numericSortKey(for: lhs.route) < Self.numericSortKey(for: rhs.route)
                }
                .map { ($0.route, $0.nearestMeters.isFinite ? $0.nearestMeters : nil) }
        }
    }

    private func toggleDisneyMapMode(_ mode: DisneyTransitMode) {
        if selectedDisneyMapModes.contains(mode) {
            selectedDisneyMapModes.remove(mode)
        } else {
            selectedDisneyMapModes.insert(mode)
            showDisneyTransit = true
            focusCameraOnDisneyModes([mode])
        }
    }

    private func focusCameraOnDisneyModes(_ modes: Set<DisneyTransitMode>) {
        let coords = disneyService.mapLines
            .filter { modes.contains($0.mode) }
            .flatMap(\.coordinates)
        guard !coords.isEmpty else { return }
        let lats = coords.map(\.latitude)
        let lons = coords.map(\.longitude)
        if let minLat = lats.min(), let maxLat = lats.max(),
           let minLon = lons.min(), let maxLon = lons.max() {
            let center = CLLocationCoordinate2D(
                latitude: (minLat + maxLat) / 2.0,
                longitude: (minLon + maxLon) / 2.0
            )
            let span = max(0.03, max(maxLat - minLat, maxLon - minLon) * 1.45)
            setLiveGuideCameraRegion(center: center, spanDelta: span, duration: 0.45)
        }
    }

    private var routePickerSheet: some View {
        NavigationStack {
            Group {
                if isUserInDisneyResort {
                    disneyRoutePickerList
                } else {
                    orlandoRoutePickerList
                }
            }
            .navigationTitle("Select a Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        isShowingRoutePicker = false
                    }
                }
            }
        }
    }

    private var disneyRoutePickerList: some View {
        let disneyModes: [(mode: DisneyTransitMode, subtitle: String)] = [
            (.monorail, "Resort Loop, Express & EPCOT Monorail Lines"),
            (.skyliner, "Caribbean Beach, Riviera, EPCOT, Hollywood Studios & Pop/AoA"),
            (.watercraft, "Seven Seas, Bay Lake, Friendship & Sassagoula Boats")
        ]

        return List {
            Section("Disney Transit Lines") {
                ForEach(disneyModes, id: \.mode) { item in
                    let isSelected = selectedDisneyMapModes.contains(item.mode)
                    Button {
                        toggleDisneyMapMode(item.mode)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? item.mode.color : .secondary)

                            Image(systemName: item.mode.symbolName)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(item.mode.color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.mode.rawValue)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.primary)
                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                NavigationLink {
                    disneyBusRoutePickerList
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bus.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Disney Buses")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                            Text("Search all Disney Resort, Park & Disney Springs bus routes")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                if !selectedDisneyMapModes.isEmpty {
                    Button("Clear Highlighted Lines", role: .destructive) {
                        selectedDisneyMapModes.removeAll()
                    }
                    .font(.caption.weight(.bold))
                }
            }

            Section("Orlando Regional Transit") {
                NavigationLink {
                    orlandoRoutePickerList
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bus.doubledecker.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.lynxPink, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("All LYNX & LYMMO Routes")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                            Text("Search & select Orlando public transit routes")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private var disneyBusRoutePickerList: some View {
        let query = disneyBusSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredRoutes = disneyService.allDisneyBusRoutes.filter { option in
            guard !query.isEmpty else { return true }
            return option.title.localizedCaseInsensitiveContains(query)
                || option.fromPlace.name.localizedCaseInsensitiveContains(query)
                || option.toPlace.name.localizedCaseInsensitiveContains(query)
                || option.lineName.localizedCaseInsensitiveContains(query)
        }

        return List(filteredRoutes) { option in
            Button {
                let suggestion = disneyService.routeSuggestion(
                    for: option,
                    near: locationManager.lastLocation?.coordinate
                )
                isShowingRoutePicker = false
                selectDisneyRouteOnMap(suggestion)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bus.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Color.blue, in: Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("\(option.lineName) · ~\(formatDuration(minutes: option.estimatedMinutes)) · \(DisneyTransitMode.bus.frequencyLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .navigationTitle("Disney Buses")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $disneyBusSearchQuery, prompt: "Search resort, park, or Disney Springs")
    }

    private var orlandoRoutePickerList: some View {
        let query = routeSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = routePickerEntries().filter { entry in
            guard !query.isEmpty else { return true }
            let route = entry.route
            return route.shortName.localizedCaseInsensitiveContains(query)
                || route.longName.localizedCaseInsensitiveContains(query)
                || shortRouteLabel(for: route.id).localizedCaseInsensitiveContains(query)
        }

        return List {
            Section {
                Toggle("Hide Stops", isOn: $hideStops)
                Toggle("Show only selected routes", isOn: $showOnlySelectedRoutes)
                Picker("Sort by", selection: $routeSortOrder) {
                    ForEach(RouteSortOrder.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }

                HStack {
                    Text("\(selectedRouteIds.count) route\(selectedRouteIds.count == 1 ? "" : "s") selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button("Clear All", role: .destructive) {
                        clearAllSelectedRoutes()
                    }
                    .font(.caption.weight(.bold))
                    .disabled(selectedRouteIds.isEmpty && activeDestinationRouteId == nil)
                }
            }

            Section("Routes") {
                ForEach(entries, id: \.route.id) { entry in
                    let route = entry.route
                    let isLymmo = TransitStaticStore.shared.isLymmoRoute(route.id)
                    let isSelected = selectedRouteIds.contains(route.id)

                    Button {
                        toggleRouteSelection(route.id)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? (isLymmo ? .green : .blue) : .secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                highlightedLymmoText(shortRouteLabel(for: route.id), baseColor: .primary)
                                    .font(.subheadline.weight(.bold))

                                if !route.longName.isEmpty {
                                    highlightedLymmoText(route.longName, baseColor: .secondary)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()

                            if let meters = entry.nearestMeters, meters < 1_000_000 {
                                Text(String(format: "%.2f mi", meters / 1609.344))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            if isLymmo {
                                Text("FREE")
                                    .font(.system(size: 9, weight: .black))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green, in: Capsule())
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Orlando Routes")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $routeSearchQuery, prompt: "Search route # or destination")
    }

    private var nearbyStopsSheet: some View {
        let anchor = locationManager.lastLocation
            ?? CLLocation(latitude: 28.5383, longitude: -81.3792)
        let candidates = showLymmoOnly
            ? TransitStaticStore.shared.allStops.filter { TransitStaticStore.shared.stopServesLymmo($0.id) }
            : TransitStaticStore.shared.allStops
        let sortedStops = Array(
            candidates.sorted { lhs, rhs in
                let dL = anchor.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
                let dR = anchor.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
                return dL < dR
            }.prefix(25)
        )

        return NavigationStack {
            List(sortedStops) { stop in
                let miles = anchor.distance(from: CLLocation(latitude: stop.latitude, longitude: stop.longitude)) / 1609.344
                let isLymmo = TransitStaticStore.shared.stopServesLymmo(stop.id)

                Button {
                    isShowingNearbyStops = false
                    selectedStop = stop
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stop.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(String(format: "%.2f mi away", miles))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if isLymmo {
                            Text("FREE")
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green, in: Capsule())
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Nearby Stops")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        isShowingNearbyStops = false
                    }
                }
            }
        }
    }

    private var dropOffStopPickerSheet: some View {
        NavigationStack {
            List(sortedRouteStopsForDropOff) { stop in
                Button {
                    applyDropOffStopSelection(stop)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(stop.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)

                            if let plan = destinationPlan {
                                let destLoc = CLLocation(
                                    latitude: plan.coordinate.latitude,
                                    longitude: plan.coordinate.longitude
                                )
                                let stopLoc = CLLocation(
                                    latitude: stop.latitude,
                                    longitude: stop.longitude
                                )
                                let miles = destLoc.distance(from: stopLoc) / 1609.344
                                Text(String(format: "%.2f mi walk to destination", miles))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if stop.id == walkToDestStop?.id {
                            Text("CURRENT")
                                .font(.caption2.weight(.black))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.purple, in: Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Select Drop-Off Stop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        isShowingDropOffStopPicker = false
                    }
                }
            }
        }
    }

    // MARK: - Disney World Resort Transit Planner

    private var resolvedDisneyFromPlace: DisneyPlace {
        if disneyFromPlaceId == "current",
           let userCoord = locationManager.lastLocation?.coordinate,
           disneyService.isInsideWDWResort(userCoord),
           let nearest = disneyService.nearestPlace(to: userCoord) {
            return nearest
        }
        if let chosen = disneyService.place(for: disneyFromPlaceId) {
            return chosen
        }
        return disneyService.place(for: "ttc") ?? disneyService.places[0]
    }

    private func checkDisneyAutoSwitch(for location: CLLocation) {
        if disneyService.isInsideWDWResort(location.coordinate) {
            if !hasAutoSwitchedToDisneyForLocation {
                hasAutoSwitchedToDisneyForLocation = true
                showDisneyTransit = true
                disneyFromPlaceId = "current"
                Task { await disneyService.refreshLiveSchedulesIfNeeded() }
                if !isLiveGuideActive && focusedBusId == nil && destinationPlan == nil {
                    setLiveGuideCameraRegion(center: location.coordinate, spanDelta: 0.045, duration: 0.45)
                }
            }
        } else {
            hasAutoSwitchedToDisneyForLocation = false
        }
    }

    private func toggleSunRailMode() {
        showSunRail.toggle()
        if showSunRail {
            sunRailService.updateActiveTrains()
            Task { await sunRailService.refreshScheduleIfNeeded() }

            let centerLoc = CLLocation(latitude: currentMapRegion.center.latitude, longitude: currentMapRegion.center.longitude)
            let nearestTrain = sunRailService.activeTrains.min {
                centerLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                < centerLoc.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
            }
            let nearestStation = TransitStaticStore.shared.sunRailStops.min {
                centerLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                < centerLoc.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
            }

            let minStationDist = nearestStation.map {
                centerLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
            } ?? .greatestFiniteMagnitude

            if let train = nearestTrain {
                let trainDist = centerLoc.distance(from: CLLocation(latitude: train.latitude, longitude: train.longitude))
                if trainDist > 12_000 || currentMapRegion.span.latitudeDelta < 0.08 {
                    setLiveGuideCameraRegion(center: train.coordinate, spanDelta: 0.14, duration: 0.45)
                }
            } else if minStationDist > 12_000, let station = nearestStation {
                setLiveGuideCameraRegion(center: station.coordinate, spanDelta: 0.16, duration: 0.45)
            }
        } else {
            focusedSunRailTrainId = nil
        }
    }

    private func toggleDisneyTransitMode() {
        showDisneyTransit.toggle()
        if showDisneyTransit {
            Task { await disneyService.refreshLiveSchedulesIfNeeded() }
            if !disneyService.isInsideWDWResort(currentMapRegion.center) {
                setLiveGuideCameraRegion(
                    center: CLLocationCoordinate2D(latitude: 28.3852, longitude: -81.5639),
                    spanDelta: 0.085,
                    duration: 0.45
                )
            }
        } else {
            clearDisneyRouteSelection()
        }
    }

    private func openDisneyPlanner(to destination: DisneyPlace) {
        showDisneyTransit = true
        disneyToPlaceId = destination.id
        if let userCoord = locationManager.lastLocation?.coordinate,
           disneyService.isInsideWDWResort(userCoord) {
            disneyFromPlaceId = "current"
        } else if disneyFromPlaceId == "current" {
            disneyFromPlaceId = destination.id == "ttc" ? "mk" : "ttc"
        }
        Task { await disneyService.refreshLiveSchedulesIfNeeded() }
        isShowingDisneyPlanner = true
    }

    private func clearDisneyRouteSelection() {
        selectedDisneyRoute = nil
        isShowingDisneyRouteDetails = false
        disneyBoardingWalkRoute = nil
        disneyBoardingSteps = []
        disneyWalkLegRoutes = [:]
        disneyWalkLegSteps = [:]
        if activeDisneyWalkId != nil {
            activeDisneyWalkId = nil
            followUserDuringLiveGuide = false
        }
        completedDisneyWalkIds = []
    }

    private func selectDisneyRouteOnMap(_ suggestion: DisneyRouteSuggestion) {
        activeCombinedDisneyOption = nil
        activeDestinationRouteId = nil
        walkToDestStop = nil
        selectedStop = nil
        boardingWalkRoute = nil
        dropOffWalkRoute = nil
        boardingSteps = []
        dropOffSteps = []

        selectedDisneyRoute = suggestion
        showDisneyTransit = true
        isShowingDisneyPlanner = false
        completedDisneyWalkIds = []
        computeDisneyWalkingDirections(for: suggestion)
        isShowingDisneyRouteDetails = true

        let coords = suggestion.legs.flatMap { [$0.fromCoordinate, $0.toCoordinate] }
        guard !coords.isEmpty else { return }
        let lats = coords.map(\.latitude)
        let lons = coords.map(\.longitude)
        if let minLat = lats.min(), let maxLat = lats.max(),
           let minLon = lons.min(), let maxLon = lons.max() {
            let center = CLLocationCoordinate2D(
                latitude: (minLat + maxLat) / 2.0,
                longitude: (minLon + maxLon) / 2.0
            )
            let span = max(0.025, max(maxLat - minLat, maxLon - minLon) * 1.55)
            setLiveGuideCameraRegion(center: center, spanDelta: span, duration: 0.45)
        }
    }

    private func computeDisneyWalkingDirections(for suggestion: DisneyRouteSuggestion) {
        disneyBoardingWalkRoute = nil
        disneyBoardingSteps = []
        disneyWalkLegRoutes = [:]
        disneyWalkLegSteps = [:]

        guard let firstLeg = suggestion.legs.first else { return }
        let startCoord = locationManager.lastLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 28.4177, longitude: -81.5812)

        let boardRequest = MKDirections.Request()
        boardRequest.source = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        boardRequest.destination = MKMapItem(placemark: MKPlacemark(coordinate: firstLeg.fromCoordinate))
        boardRequest.transportType = .walking

        MKDirections(request: boardRequest).calculate { response, _ in
            guard let route = response?.routes.first else { return }
            let steps = route.steps.enumerated().compactMap { idx, step -> WalkStepItem? in
                let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return WalkStepItem(
                    id: "db_\(idx)",
                    instruction: text,
                    distanceMeters: step.distance,
                    coordinate: step.polyline.coordinate
                )
            }
            DispatchQueue.main.async {
                guard self.selectedDisneyRoute?.id == suggestion.id else { return }
                self.disneyBoardingWalkRoute = route
                self.disneyBoardingSteps = steps
            }
        }

        for leg in suggestion.legs where leg.mode == .walk {
            let legRequest = MKDirections.Request()
            legRequest.source = MKMapItem(placemark: MKPlacemark(coordinate: leg.fromCoordinate))
            legRequest.destination = MKMapItem(placemark: MKPlacemark(coordinate: leg.toCoordinate))
            legRequest.transportType = .walking

            MKDirections(request: legRequest).calculate { response, _ in
                guard let route = response?.routes.first else { return }
                let steps = route.steps.enumerated().compactMap { idx, step -> WalkStepItem? in
                    let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return WalkStepItem(
                        id: "dl_\(leg.id)_\(idx)",
                        instruction: text,
                        distanceMeters: step.distance,
                        coordinate: step.polyline.coordinate
                    )
                }
                DispatchQueue.main.async {
                    guard self.selectedDisneyRoute?.id == suggestion.id else { return }
                    self.disneyWalkLegRoutes[leg.id] = route
                    self.disneyWalkLegSteps[leg.id] = steps
                }
            }
        }
    }

    private func disneyRouteDetailSheet(for route: DisneyRouteSuggestion) -> some View {
        let firstLeg = route.legs.first

        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: route.primaryMode.symbolName)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(route.primaryMode.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(route.title)
                                .font(.subheadline.weight(.bold))
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(route.isOperatingNow ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text("\(formatDuration(minutes: route.totalMinutes)) est. · \(route.operatingStatusText)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if let firstLeg {
                        VStack(alignment: .leading, spacing: 8) {
                            if completedDisneyWalkIds.contains("disney_boarding") {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    Text("Walk to \(firstLeg.fromName) — Completed")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                HStack {
                                    Label("Walk to \(firstLeg.fromName)", systemImage: "figure.walk")
                                        .font(.headline)
                                    Spacer()
                                    Button("Start") {
                                        startDisneyWalkGuide(
                                            walkId: "disney_boarding",
                                            title: "Walk to \(firstLeg.fromName)",
                                            fallbackCoordinate: firstLeg.fromCoordinate,
                                            fromDisneySheet: true
                                        )
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                    .controlSize(.small)
                                }

                                if disneyBoardingSteps.isEmpty {
                                    Text("Head toward \(firstLeg.fromName) to board \(firstLeg.lineName).")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else {
                                    ForEach(Array(disneyBoardingSteps.enumerated()), id: \.element.id) { idx, step in
                                        HStack(alignment: .top, spacing: 8) {
                                            Text("\(idx + 1).")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.orange)
                                            Text(step.instruction)
                                                .font(.subheadline)
                                        }
                                    }
                                }
                            }
                        }

                        Divider()
                    }

                    ForEach(Array(route.legs.enumerated()), id: \.element.id) { idx, leg in
                        VStack(alignment: .leading, spacing: 8) {
                            if leg.mode == .walk {
                                if completedDisneyWalkIds.contains(leg.id) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                        Text("\(leg.lineName) to \(leg.toName) — Completed")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    HStack {
                                        Label("Leg \(idx + 1): \(leg.lineName)", systemImage: "figure.walk")
                                            .font(.headline)
                                        Spacer()
                                        Button("Start") {
                                            startDisneyWalkGuide(
                                                walkId: leg.id,
                                                title: "Walk to \(leg.toName)",
                                                fallbackCoordinate: leg.toCoordinate,
                                                fromDisneySheet: true
                                            )
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.teal)
                                        .controlSize(.small)
                                    }

                                    let legSteps = disneyWalkLegSteps[leg.id] ?? []
                                    if legSteps.isEmpty {
                                        Text("Walk from \(leg.fromName) to \(leg.toName) (~\(formatDuration(minutes: leg.estimatedMinutes))).")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        ForEach(Array(legSteps.enumerated()), id: \.element.id) { stepIdx, step in
                                            HStack(alignment: .top, spacing: 8) {
                                                Text("\(stepIdx + 1).")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.teal)
                                                Text(step.instruction)
                                                    .font(.subheadline)
                                            }
                                        }
                                    }
                                }
                            } else {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: leg.mode.symbolName)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 28, height: 28)
                                        .background(leg.mode.color, in: Circle())

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Leg \(idx + 1): \(leg.lineName)")
                                            .font(.subheadline.weight(.bold))
                                        Text("\(leg.fromName) → \(leg.toName)")
                                            .font(.subheadline)
                                        Text("\(formatDuration(minutes: leg.estimatedMinutes)) · \(leg.frequencyText)\(leg.notes.map { " · \($0)" } ?? "")")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }

                        if idx < route.legs.count - 1 {
                            Divider()
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Disney Directions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        isShowingDisneyRouteDetails = false
                    }
                }
            }
        }
    }

    private var disneyPlannerSheet: some View {
        let fromPlace = resolvedDisneyFromPlace
        let toPlace = disneyService.place(for: disneyToPlaceId) ?? disneyService.places[0]
        let suggestions = disneyService.routes(from: fromPlace.id, to: toPlace.id)
        let nearestIfOnProperty: DisneyPlace? = {
            guard let userCoord = locationManager.lastLocation?.coordinate,
                  disneyService.isInsideWDWResort(userCoord) else { return nil }
            return disneyService.nearestPlace(to: userCoord)
        }()

        return NavigationStack {
            List {
                Section("Trip Within Walt Disney World") {
                    Picker("From", selection: $disneyFromPlaceId) {
                        if let nearest = nearestIfOnProperty {
                            Text("My Location (near \(nearest.shortName))").tag("current")
                        }
                        ForEach(disneyService.places) { place in
                            Text(place.shortName).tag(place.id)
                        }
                    }

                    Picker("To", selection: $disneyToPlaceId) {
                        ForEach(disneyService.places) { place in
                            Text(place.shortName).tag(place.id)
                        }
                    }

                    Button {
                        let currentResolvedFrom = fromPlace.id
                        disneyFromPlaceId = toPlace.id
                        disneyToPlaceId = currentResolvedFrom
                    } label: {
                        Label("Swap Origin & Destination", systemImage: "arrow.up.arrow.down")
                            .font(.caption.weight(.bold))
                    }
                }

                Section("Recommended Disney Transportation") {
                    if fromPlace.id == toPlace.id {
                        Text("Origin and destination are the same location.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if suggestions.isEmpty {
                        Text("No direct internal route found between these two points.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(suggestions) { suggestion in
                            Button {
                                selectDisneyRouteOnMap(suggestion)
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Image(systemName: suggestion.primaryMode.symbolName)
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.white)
                                            .frame(width: 28, height: 28)
                                            .background(suggestion.primaryMode.color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(suggestion.title)
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(.primary)

                                                if suggestion.isRecommended {
                                                    Text("BEST")
                                                        .font(.system(size: 9, weight: .black))
                                                        .foregroundStyle(.white)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 2)
                                                        .background(Color.green, in: Capsule())
                                                }
                                            }

                                            Text("\(formatDuration(minutes: suggestion.totalMinutes)) est. · \(suggestion.legs.count == 1 ? "Direct" : "\(suggestion.legs.count - 1) transfer")")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }

                                        Spacer()

                                        Image(systemName: "map")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.indigo)
                                    }

                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(suggestion.isOperatingNow ? Color.green : Color.orange)
                                            .frame(width: 7, height: 7)
                                        Text(suggestion.operatingStatusText)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }

                                    ForEach(suggestion.legs) { leg in
                                        HStack(alignment: .top, spacing: 6) {
                                            Image(systemName: leg.mode.symbolName)
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(leg.mode.color)
                                                .frame(width: 14)

                                            VStack(alignment: .leading, spacing: 1) {
                                                Text("\(leg.lineName): \(leg.fromName) → \(leg.toName)")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text("\(formatDuration(minutes: leg.estimatedMinutes)) · \(leg.frequencyText)\(leg.notes.map { " · \($0)" } ?? "")")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section {
                    if disneyService.isRefreshingSchedules && disneyService.parkSchedules.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading live Walt Disney World park hours...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if disneyService.parkSchedules.isEmpty {
                        Text("Live park schedules unavailable offline; typical resort transit operates ~45 min before park open through ~90 min after park close.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(disneyService.parkSchedules) { schedule in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(schedule.parkName)
                                        .font(.caption.weight(.semibold))
                                    Text(schedule.hoursSummary)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(schedule.isOpenNow ? "OPEN" : "CLOSED")
                                    .font(.system(size: 9, weight: .black))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(schedule.isOpenNow ? Color.green : Color.secondary, in: Capsule())
                            }
                        }
                    }
                } header: {
                    Text("Live Park Operating Hours")
                } footer: {
                    Text("Live park hours via ThemeParks.wiki. Disney does not publish public live GPS feeds for Monorails, Skyliner, boats, or resort buses; transit times and frequencies are estimates.")
                }
            }
            .navigationTitle("Disney Resort Transit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        isShowingDisneyPlanner = false
                    }
                }
            }
        }
    }

    // MARK: - Destination Search & Route Selection

    private var searchAnchorCoordinate: CLLocationCoordinate2D {
        locationManager.lastLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)
    }

    private func handleMainMapTap() {
        if isDestinationFieldFocused {
            isDestinationFieldFocused = false
            searchResults = []
            searchCompleter.clear()
            return
        }
        if !searchResults.isEmpty || !searchCompleter.completions.isEmpty {
            searchResults = []
            searchCompleter.clear()
            return
        }
        guard Date().timeIntervalSince(lastBusTapTimestamp) > 0.25 else { return }

        if focusedBusId != nil {
            focusedBusId = nil
            return
        }

        if focusedSunRailTrainId != nil {
            focusedSunRailTrainId = nil
            return
        }

        if (destinationPlan != nil || activeDestinationRouteId != nil || !singleRouteOptions.isEmpty || !combinedDisneyOptions.isEmpty),
           !isLiveGuideActive {
            let now = Date()
            if now.timeIntervalSince(lastDestinationDismissTapDate) <= 2.5 {
                lastDestinationDismissTapDate = .distantPast
                clearDestinationState()
            } else {
                lastDestinationDismissTapDate = now
            }
        }
    }

    private func searchDestinations() {
        let query = destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            activeLocalSearch?.cancel()
            searchResults = []
            return
        }

        activeLocalSearch?.cancel()
        let token = UUID()
        latestSearchToken = token

        let anchor = searchAnchorCoordinate
        let anchorLocation = CLLocation(latitude: anchor.latitude, longitude: anchor.longitude)
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(
            center: anchor,
            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
        )

        let search = MKLocalSearch(request: request)
        activeLocalSearch = search
        search.start { response, _ in
            guard let items = response?.mapItems else { return }
            let sorted = items.sorted { lhs, rhs in
                let dL = anchorLocation.distance(from: CLLocation(latitude: lhs.placemark.coordinate.latitude, longitude: lhs.placemark.coordinate.longitude))
                let dR = anchorLocation.distance(from: CLLocation(latitude: rhs.placemark.coordinate.latitude, longitude: rhs.placemark.coordinate.longitude))
                let localL = dL <= 120_000
                let localR = dR <= 120_000
                if localL != localR { return localL }
                return dL < dR
            }
            DispatchQueue.main.async {
                guard self.latestSearchToken == token else { return }
                self.searchResults = sorted
            }
        }
    }

    private func selectSearchCompletion(_ completion: MKLocalSearchCompletion) {
        activeLocalSearch?.cancel()
        let token = UUID()
        latestSearchToken = token

        let request = MKLocalSearch.Request(completion: completion)
        request.region = MKCoordinateRegion(
            center: searchAnchorCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
        )

        let search = MKLocalSearch(request: request)
        activeLocalSearch = search
        search.start { response, _ in
            guard let item = response?.mapItems.first else { return }
            DispatchQueue.main.async {
                guard self.latestSearchToken == token else { return }
                self.selectDestinationMapItem(item)
            }
        }
    }

    private func selectDestinationMapItem(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        let title = item.name ?? "Destination"
        let subtitle = item.placemark.title ?? ""

        suppressNextQuerySearch = true
        isDestinationFieldFocused = false
        lastDestinationDismissTapDate = .distantPast
        destinationPlan = DestinationPlan(title: title, subtitle: subtitle, coordinate: coord)
        destinationQuery = title
        searchResults = []
        searchCompleter.clear()
        computeDestinationRoutes(to: coord, title: title)
    }

    private func clearDestinationState() {
        activeLocalSearch?.cancel()
        latestSearchToken = UUID()
        suppressNextQuerySearch = false
        isDestinationFieldFocused = false
        lastDestinationDismissTapDate = .distantPast
        destinationQuery = ""
        searchResults = []
        searchCompleter.clear()
        destinationPlan = nil
        singleRouteOptions = []
        combinedDisneyOptions = []
        activeCombinedDisneyOption = nil
        clearDisneyRouteSelection()
        activeDestinationRouteId = nil
        walkToDestStop = nil
        boardingWalkRoute = nil
        dropOffWalkRoute = nil
        boardingSteps = []
        dropOffSteps = []
        activeGuideLeg = nil
        completedWalkLegs = []
        lastSheetStopBeforeGuide = nil
        pendingStopSheetScrollAnchor = nil
    }

    private func computeDestinationRoutes(to destCoord: CLLocationCoordinate2D, title: String) {
        // Reset active route/directions so selecting a "Where to?" result presents Route Options first
        activeCombinedDisneyOption = nil
        clearDisneyRouteSelection()
        activeDestinationRouteId = nil
        walkToDestStop = nil
        boardingWalkRoute = nil
        dropOffWalkRoute = nil
        boardingSteps = []
        dropOffSteps = []
        selectedStop = nil
        activeGuideLeg = nil
        completedWalkLegs = []
        lastSheetStopBeforeGuide = nil
        pendingStopSheetScrollAnchor = nil

        let userLoc = locationManager.lastLocation
            ?? CLLocation(latitude: 28.5383, longitude: -81.3792)
        let destLoc = CLLocation(latitude: destCoord.latitude, longitude: destCoord.longitude)

        var options: [SingleRouteOption] = []
        var combinedOptions: [CombinedDisneyOption] = []

        let matchedDisneyDest = disneyService.matchingPlace(title: title, coordinate: destCoord)
        if matchedDisneyDest != nil {
            Task { await disneyService.refreshLiveSchedulesIfNeeded() }
        }

        let skipLynxForInternalDisneyTrip = isUserInDisneyResort
            && disneyService.isInsideWDWResort(destCoord)
            && selectedRouteIds.isEmpty

        if !skipLynxForInternalDisneyTrip {
            for route in TransitStaticStore.shared.routes {
                let stops = TransitStaticStore.shared.stops(for: route.id)
                guard !stops.isEmpty else { continue }

                guard let nearestBoarding = stops.min(by: {
                    userLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                    < userLoc.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
                }) else { continue }

                let minFromUser = userLoc.distance(from: CLLocation(latitude: nearestBoarding.latitude, longitude: nearestBoarding.longitude))
                let minToDest = stops.map {
                    destLoc.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                }.min() ?? .greatestFiniteMagnitude

                if minFromUser <= 2400 && minToDest <= 2400 {
                    options.append(
                        SingleRouteOption(
                            routeId: route.id,
                            routeShortName: route.shortName,
                            routeLongName: route.longName,
                            walkToStopMeters: minFromUser,
                            walkFromDropOffMeters: minToDest
                        )
                    )
                }

                if let disneyDest = matchedDisneyDest,
                   minFromUser <= 2400,
                   !disneyService.isInsideWDWResort(userLoc.coordinate) || minToDest > 800 {
                    let connections = disneyService.transferConnections(for: stops, destination: disneyDest)
                    if let best = connections.first {
                        let lynxRideMins = TransitStaticStore.shared.estimatedRideMinutes(
                            routeId: route.id,
                            fromStop: nearestBoarding,
                            toStop: best.transferStop
                        ) ?? {
                            let boardLoc = CLLocation(latitude: nearestBoarding.latitude, longitude: nearestBoarding.longitude)
                            let transferLoc = CLLocation(latitude: best.transferStop.latitude, longitude: best.transferStop.longitude)
                            let dist = max(400, boardLoc.distance(from: transferLoc))
                            return max(2, Int((dist / (9.0 * 60.0)).rounded()))
                        }()

                        let walkToBoardMin = max(1, Int((minFromUser / (1.35 * 60.0)).rounded()))
                        let transferWalkMin = max(1, Int((best.walkMeters / (1.35 * 60.0)).rounded()))
                        let totalMin = walkToBoardMin + lynxRideMins + transferWalkMin + best.disneyRoute.totalMinutes

                        let lynxOpt = SingleRouteOption(
                            routeId: route.id,
                            routeShortName: route.shortName,
                            routeLongName: route.longName,
                            walkToStopMeters: minFromUser,
                            walkFromDropOffMeters: best.walkMeters
                        )

                        combinedOptions.append(
                            CombinedDisneyOption(
                                id: "\(route.id)->\(best.hub.id)->\(disneyDest.id)",
                                lynxOption: lynxOpt,
                                boardingStop: nearestBoarding,
                                transferStop: best.transferStop,
                                transferHub: best.hub,
                                destinationPlace: disneyDest,
                                disneyRoute: best.disneyRoute,
                                lynxRideMinutes: lynxRideMins,
                                transferWalkMinutes: transferWalkMin,
                                walkToBoardingMinutes: walkToBoardMin,
                                totalMinutes: totalMin
                            )
                        )
                    }
                }
            }
        }

        options.sort {
            ($0.walkToStopMeters + $0.walkFromDropOffMeters) < ($1.walkToStopMeters + $1.walkFromDropOffMeters)
        }
        combinedOptions.sort { $0.totalMinutes < $1.totalMinutes }

        singleRouteOptions = options
        combinedDisneyOptions = combinedOptions

        setLiveGuideCameraRegion(center: destCoord, spanDelta: 0.035, duration: 0.45)
    }

    private func selectCombinedDisneyOption(_ option: CombinedDisneyOption) {
        lastDestinationDismissTapDate = .distantPast
        activeCombinedDisneyOption = option
        activeDestinationRouteId = option.lynxOption.routeId
        selectedDisneyRoute = option.disneyRoute
        walkToDestStop = option.transferStop
        dropOffWalkRoute = nil
        dropOffSteps = []
        activeGuideLeg = nil
        boardingStepIndex = 0
        dropOffStepIndex = 0
        showDropOffHandoffPrompt = false
        pendingDropOffStopSelection = false
        completedWalkLegs = []
        lastSheetStopBeforeGuide = nil
        pendingStopSheetScrollAnchor = nil
        focusedBusId = nil

        selectedStop = option.boardingStop
        drawWalkingPathToNearestStop(for: option.lynxOption.routeId, targetStop: option.boardingStop)
    }

    private func selectSingleRouteOption(_ option: SingleRouteOption) {
        lastDestinationDismissTapDate = .distantPast
        activeCombinedDisneyOption = nil
        selectedDisneyRoute = nil
        activeDestinationRouteId = option.routeId
        activeGuideLeg = nil
        boardingStepIndex = 0
        dropOffStepIndex = 0
        showDropOffHandoffPrompt = false
        pendingDropOffStopSelection = false
        completedWalkLegs = []
        lastSheetStopBeforeGuide = nil
        pendingStopSheetScrollAnchor = nil
        focusedBusId = nil

        let routeStops = TransitStaticStore.shared.stops(for: option.routeId)
        let anchor = locationManager.lastLocation
            ?? CLLocation(latitude: 28.5383, longitude: -81.3792)

        let nearestBoardingStop = routeStops.min { lhs, rhs in
            let dL = anchor.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
            let dR = anchor.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
            if abs(dL - dR) > 0.5 { return dL < dR }
            return lhs.id < rhs.id
        }

        if let plan = destinationPlan {
            let destLocation = CLLocation(
                latitude: plan.coordinate.latitude,
                longitude: plan.coordinate.longitude
            )
            walkToDestStop = routeStops.min { lhs, rhs in
                let dL = destLocation.distance(from: CLLocation(latitude: lhs.latitude, longitude: lhs.longitude))
                let dR = destLocation.distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
                if abs(dL - dR) > 0.5 { return dL < dR }
                return lhs.id < rhs.id
            }
        } else {
            walkToDestStop = nil
        }

        selectedStop = nearestBoardingStop
        drawWalkingPathToNearestStop(for: option.routeId, targetStop: nearestBoardingStop)
        drawWalkingPathFromDropOffToDestination(for: option.routeId)
    }

    private func applyDropOffStopSelection(_ newStop: BusStop) {
        walkToDestStop = newStop
        dropOffStepIndex = 0
        dropOffWalkRoute = nil
        dropOffSteps = []
        isShowingDropOffStopPicker = false

        if let routeId = activeDestinationRouteId {
            drawWalkingPathFromDropOffToDestination(for: routeId)
        }
    }

    // MARK: - Walking Directions (MKDirections)

    private func drawWalkingPathToNearestStop(for routeId: String, targetStop: BusStop?) {
        guard let stop = targetStop else { return }
        let startCoord = locationManager.lastLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: stop.coordinate))
        request.transportType = .walking

        MKDirections(request: request).calculate { response, _ in
            guard let route = response?.routes.first else { return }
            DispatchQueue.main.async {
                self.boardingWalkRoute = route
                self.boardingSteps = route.steps.enumerated().compactMap { idx, step in
                    let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return WalkStepItem(
                        id: "b_\(idx)",
                        instruction: text,
                        distanceMeters: step.distance,
                        coordinate: step.polyline.coordinate
                    )
                }
            }
        }
    }

    private func drawWalkingPathFromDropOffToDestination(for routeId: String) {
        guard let plan = destinationPlan, let dropStop = walkToDestStop else { return }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: dropStop.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: plan.coordinate))
        request.transportType = .walking

        MKDirections(request: request).calculate { response, _ in
            guard let route = response?.routes.first else { return }
            DispatchQueue.main.async {
                self.dropOffWalkRoute = route
                self.dropOffSteps = route.steps.enumerated().compactMap { idx, step in
                    let text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return WalkStepItem(
                        id: "d_\(idx)",
                        instruction: text,
                        distanceMeters: step.distance,
                        coordinate: step.polyline.coordinate
                    )
                }
            }
        }
    }

    // MARK: - Live Guidance Camera & Step Progression

    private func steps(for leg: WalkLeg) -> [WalkStepItem] {
        leg == .boarding ? boardingSteps : dropOffSteps
    }

    private func centerOnCurrentLocation() {
        locationManager.requestWhenInUsePermission()
        let target = locationManager.lastLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 28.5383, longitude: -81.3792)
        setLiveGuideCameraRegion(center: target, spanDelta: 0.015, duration: 0.35)
    }

    private func startWalkGuide(for leg: WalkLeg) {
        if let currentSheetStop = selectedStop {
            lastSheetStopBeforeGuide = currentSheetStop
        } else if lastSheetStopBeforeGuide == nil {
            lastSheetStopBeforeGuide = (leg == .boarding)
                ? activeGuideTargetStop
                : (walkToDestStop ?? activeGuideTargetStop)
        }

        activeGuideLeg = leg
        followUserDuringLiveGuide = true
        selectedStop = nil
        focusCameraOnLiveGuideStart(for: leg)
    }

    private func stopWalkGuide(completed: Bool) {
        let finishedLeg = activeGuideLeg
        activeGuideLeg = nil
        followUserDuringLiveGuide = false
        showDropOffHandoffPrompt = false

        if completed, let leg = finishedLeg {
            completedWalkLegs.insert(leg)
            if leg == .boarding {
                boardingStepIndex = max(0, steps(for: .boarding).count - 1)
                pendingStopSheetScrollAnchor = "dropOffLegAnchor"
            } else {
                dropOffStepIndex = max(0, steps(for: .dropOff).count - 1)
                pendingStopSheetScrollAnchor = nil
            }
        } else if let leg = finishedLeg {
            pendingStopSheetScrollAnchor = (leg == .boarding) ? "boardingLegAnchor" : "dropOffLegAnchor"
        }

        let stopToRestore = lastSheetStopBeforeGuide
            ?? (finishedLeg == .dropOff ? walkToDestStop : activeGuideTargetStop)
            ?? activeGuideTargetStop
            ?? walkToDestStop

        if let stopToRestore {
            selectedStop = stopToRestore
        }
    }

    private func scrollToPendingLegIfNeeded(with proxy: ScrollViewProxy) {
        guard let anchor = pendingStopSheetScrollAnchor else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo(anchor, anchor: .top)
            }
            pendingStopSheetScrollAnchor = nil
        }
    }

    private func setLiveGuideCameraRegion(
        center: CLLocationCoordinate2D,
        spanDelta: CLLocationDegrees,
        duration: Double = 0.35
    ) {
        let targetRegion = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: spanDelta, longitudeDelta: spanDelta)
        )
        currentMapRegion = targetRegion
        mapLatitudeDelta = spanDelta
        isProgrammaticCameraUpdate = true
        withAnimation(.easeInOut(duration: duration)) {
            cameraPosition = .region(targetRegion)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.1) {
            isProgrammaticCameraUpdate = false
        }
    }

    private func focusCameraOnLiveGuideStart(for leg: WalkLeg) {
        let fallbackCoord: CLLocationCoordinate2D? = {
            switch leg {
            case .boarding:
                return steps(for: .boarding).first?.coordinate
                    ?? activeGuideTargetStop?.coordinate
                    ?? selectedStop?.coordinate
            case .dropOff:
                return steps(for: .dropOff).first?.coordinate
                    ?? walkToDestStop?.coordinate
                    ?? destinationPlan?.coordinate
            }
        }()

        guard let center = locationManager.lastLocation?.coordinate ?? fallbackCoord else { return }
        followUserDuringLiveGuide = true
        setLiveGuideCameraRegion(center: center, spanDelta: 0.006, duration: 0.45)
    }

    private func recenterLiveGuideOnUserLocation(for leg: WalkLeg) {
        locationManager.requestWhenInUsePermission()
        followUserDuringLiveGuide = true

        let fallbackCoord: CLLocationCoordinate2D? = {
            switch leg {
            case .boarding:
                return steps(for: .boarding).first?.coordinate
                    ?? activeGuideTargetStop?.coordinate
                    ?? selectedStop?.coordinate
            case .dropOff:
                return steps(for: .dropOff).first?.coordinate
                    ?? walkToDestStop?.coordinate
                    ?? destinationPlan?.coordinate
            }
        }()

        guard let center = locationManager.lastLocation?.coordinate ?? fallbackCoord else { return }
        let targetDelta = min(mapLatitudeDelta, 0.006)
        setLiveGuideCameraRegion(center: center, spanDelta: targetDelta, duration: 0.4)
    }

    private func focusCameraOnDropOffStop() {
        guard let dropOff = walkToDestStop else { return }
        followUserDuringLiveGuide = false
        if selectedStop != nil {
            selectedStop = nil
        }
        setLiveGuideCameraRegion(center: dropOff.coordinate, spanDelta: 0.006, duration: 0.45)
    }

    private func advanceStepManually(for leg: WalkLeg) {
        let total = steps(for: leg).count
        guard total > 0 else { return }
        if leg == .boarding {
            boardingStepIndex = min(total - 1, boardingStepIndex + 1)
        } else {
            dropOffStepIndex = min(total - 1, dropOffStepIndex + 1)
        }
    }

    private func advanceWalkStepIfNearTarget(userLocation: CLLocation) {
        if let disneyWalkId = activeDisneyWalkId {
            let list = disneySteps(for: disneyWalkId)
            guard list.indices.contains(disneyWalkStepIndex), disneyWalkStepIndex + 1 < list.count else { return }
            let nextCoord = list[disneyWalkStepIndex + 1].coordinate
            let nextLoc = CLLocation(latitude: nextCoord.latitude, longitude: nextCoord.longitude)
            if userLocation.distance(from: nextLoc) < 18 {
                disneyWalkStepIndex += 1
            }
            return
        }

        guard let leg = activeGuideLeg else { return }
        let list = steps(for: leg)
        let idx = (leg == .boarding) ? boardingStepIndex : dropOffStepIndex
        guard list.indices.contains(idx), idx + 1 < list.count else { return }

        let nextCoord = list[idx + 1].coordinate
        let nextLoc = CLLocation(latitude: nextCoord.latitude, longitude: nextCoord.longitude)
        if userLocation.distance(from: nextLoc) < 18 {
            if leg == .boarding {
                boardingStepIndex += 1
            } else {
                dropOffStepIndex += 1
            }
        }
    }

    private func disneySteps(for walkId: String) -> [WalkStepItem] {
        if walkId == "disney_boarding" {
            return disneyBoardingSteps
        }
        return disneyWalkLegSteps[walkId] ?? []
    }

    private func startDisneyWalkGuide(
        walkId: String,
        title: String,
        fallbackCoordinate: CLLocationCoordinate2D,
        fromDisneySheet: Bool
    ) {
        activeGuideLeg = nil
        activeDisneyWalkId = walkId
        activeDisneyWalkTitle = title
        disneyWalkStepIndex = 0
        restoreDisneySheetAfterWalk = fromDisneySheet
        followUserDuringLiveGuide = true
        isShowingDisneyRouteDetails = false
        selectedStop = nil

        let center = locationManager.lastLocation?.coordinate
            ?? disneySteps(for: walkId).first?.coordinate
            ?? fallbackCoordinate
        setLiveGuideCameraRegion(center: center, spanDelta: 0.006, duration: 0.45)
    }

    private func stopDisneyWalkGuide(completed: Bool) {
        if completed, let walkId = activeDisneyWalkId {
            completedDisneyWalkIds.insert(walkId)
            disneyWalkStepIndex = max(0, disneySteps(for: walkId).count - 1)
        }
        activeDisneyWalkId = nil
        followUserDuringLiveGuide = false
        if restoreDisneySheetAfterWalk && selectedDisneyRoute != nil {
            isShowingDisneyRouteDetails = true
        }
        restoreDisneySheetAfterWalk = false
    }

    private func recenterDisneyWalkOnUserLocation(for walkId: String) {
        locationManager.requestWhenInUsePermission()
        followUserDuringLiveGuide = true
        let fallback = disneySteps(for: walkId).first?.coordinate
            ?? selectedDisneyRoute?.legs.first?.fromCoordinate
            ?? CLLocationCoordinate2D(latitude: 28.4177, longitude: -81.5812)
        let center = locationManager.lastLocation?.coordinate ?? fallback
        let targetDelta = min(mapLatitudeDelta, 0.006)
        setLiveGuideCameraRegion(center: center, spanDelta: targetDelta, duration: 0.4)
    }
}

// MARK: - LYNX Brand Color

private extension Color {
    static let lynxPink = Color(red: 0.92, green: 0.08, blue: 0.55)
}

// MARK: - Vehicle & Stop Marker Views

private struct TopDownBusIconView: View {
    let isLymmo: Bool
    let bearing: Double?

    private var bodyColor: Color {
        isLymmo ? .green : .lynxPink
    }

    private var headingDegrees: Double {
        guard let bearing, bearing.isFinite else { return 0 }
        return bearing
    }

    var body: some View {
        ZStack {
            // Side mirrors near front
            HStack(spacing: 19) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(bodyColor)
                    .frame(width: 2.5, height: 4)
                    .overlay(RoundedRectangle(cornerRadius: 1).stroke(.white, lineWidth: 0.75))
                RoundedRectangle(cornerRadius: 1)
                    .fill(bodyColor)
                    .frame(width: 2.5, height: 4)
                    .overlay(RoundedRectangle(cornerRadius: 1).stroke(.white, lineWidth: 0.75))
            }
            .offset(y: -10)

            // Main bus chassis (front at top)
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(bodyColor)
                .frame(width: 19, height: 34)
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .stroke(.white, lineWidth: 1.8)
                )
                .shadow(color: .black.opacity(0.28), radius: 3, y: 1.5)

            // Headlights at front corners (top)
            HStack(spacing: 9) {
                Capsule()
                    .fill(Color(red: 1.0, green: 0.95, blue: 0.55))
                    .frame(width: 4, height: 2.5)
                    .shadow(color: .yellow.opacity(0.9), radius: 2)
                Capsule()
                    .fill(Color(red: 1.0, green: 0.95, blue: 0.55))
                    .frame(width: 4, height: 2.5)
                    .shadow(color: .yellow.opacity(0.9), radius: 2)
            }
            .offset(y: -15)

            // Front windshield
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .fill(Color(red: 0.10, green: 0.18, blue: 0.28))
                .frame(width: 14, height: 4.5)
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .stroke(Color.cyan.opacity(0.45), lineWidth: 0.6)
                )
                .offset(y: -10.5)

            // Left & right passenger side windows
            HStack(spacing: 12.5) {
                VStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color(red: 0.10, green: 0.18, blue: 0.28))
                            .frame(width: 2.2, height: 4.8)
                    }
                }
                VStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color(red: 0.10, green: 0.18, blue: 0.28))
                            .frame(width: 2.2, height: 4.8)
                    }
                }
            }
            .offset(y: 1.5)

            // Roof AC / hatch detail for top-down depth
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(.white.opacity(0.26))
                .frame(width: 8, height: 10)
                .offset(y: 1.5)

            // Rear window
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color(red: 0.10, green: 0.18, blue: 0.28))
                .frame(width: 12, height: 2.5)
                .offset(y: 12.5)

            // Rear taillights at bottom corners
            HStack(spacing: 10) {
                Capsule()
                    .fill(Color.red.opacity(0.9))
                    .frame(width: 3, height: 1.8)
                Capsule()
                    .fill(Color.red.opacity(0.9))
                    .frame(width: 3, height: 1.8)
            }
            .offset(y: 15.2)
        }
        .rotationEffect(.degrees(headingDegrees))
        .frame(width: 36, height: 36)
    }
}

private struct TransitStopPinView: View {
    let stopName: String
    let isLymmo: Bool
    let isSelected: Bool

    private var pinColor: Color {
        isLymmo ? .green : .blue
    }

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                Circle()
                    .fill(pinColor)
                    .frame(width: isSelected ? 30 : 24, height: isSelected ? 30 : 24)
                    .overlay(Circle().stroke(.white, lineWidth: isSelected ? 2.5 : 2))

                Image(systemName: isLymmo ? "tram.fill" : "bus.fill")
                    .font(.system(size: isSelected ? 13 : 11, weight: .bold))
                    .foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)

            if isLymmo {
                Text("FREE")
                    .font(.system(size: 8, weight: .black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.green, in: Capsule())
                    .overlay(Capsule().stroke(.white, lineWidth: 1))
            }
        }
        .accessibilityLabel("\(stopName), \(isLymmo ? "LYMMO free stop" : "LYNX bus stop")")
    }
}

private struct DropOffStopMarkerView: View {
    let stopName: String

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .fill(Color.purple)
                    .frame(width: 34, height: 34)
                    .overlay(Circle().stroke(.white, lineWidth: 2.5))

                Image(systemName: "mappin.and.ellipse")
                    .font(.system(size: 15, weight: .black))
                    .foregroundStyle(.white)
            }
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)

            HStack(spacing: 4) {
                Text("DROP OFF")
                    .font(.system(size: 9, weight: .black))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.purple, in: Capsule())

                Text(stopName)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.purple.opacity(0.65), lineWidth: 1.5))
            .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
        }
    }
}

// MARK: - SunRail Train & Whimsical Disney Overlays

private struct TopDownSunRailTrainIconView: View {
    let bearing: Double

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.purple)
                .frame(width: 16, height: 34)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(.white, lineWidth: 1.8)
                )
                .shadow(color: .black.opacity(0.28), radius: 3, y: 1.5)

            // Front headlights
            HStack(spacing: 7) {
                Circle()
                    .fill(Color(red: 1.0, green: 0.95, blue: 0.6))
                    .frame(width: 3, height: 3)
                Circle()
                    .fill(Color(red: 1.0, green: 0.95, blue: 0.6))
                    .frame(width: 3, height: 3)
            }
            .offset(y: -14)

            // Cab windshield
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color(red: 0.12, green: 0.14, blue: 0.28))
                .frame(width: 11, height: 4.5)
                .offset(y: -9.5)

            // Passenger coach roof accent & windows
            RoundedRectangle(cornerRadius: 1.5)
                .fill(.white.opacity(0.32))
                .frame(width: 5, height: 15)
                .offset(y: 2.5)
        }
        .rotationEffect(.degrees(bearing.isFinite ? bearing : 0))
        .frame(width: 36, height: 36)
    }
}

private struct DisneyWhimsicalOverlayView: View {
    @State private var twinkle = false

    private var magicGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 1.0, green: 0.84, blue: 0.25), // Pixie gold
                Color.pink,
                Color.purple,
                Color.indigo,
                Color.cyan,
                Color(red: 1.0, green: 0.84, blue: 0.25)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        ZStack {
            // Soft enchanted sky washes along top & bottom edges
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        Color.indigo.opacity(0.16),
                        Color.purple.opacity(0.10),
                        Color.cyan.opacity(0.04),
                        .clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 250)
                Spacer()
                LinearGradient(
                    colors: [
                        .clear,
                        Color.purple.opacity(0.08),
                        Color.indigo.opacity(0.13)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 140)
            }
            .ignoresSafeArea()

            // Full-bleed glowing aura with rounded inside edges that flares outward
            RoundedRectangle(cornerRadius: 42, style: .continuous)
                .strokeBorder(magicGradient.opacity(twinkle ? 0.36 : 0.22), lineWidth: 28)
                .blur(radius: 14)
                .ignoresSafeArea()

            // Translucent rounded-inside border that flares out to screen edges
            RoundedRectangle(cornerRadius: 42, style: .continuous)
                .strokeBorder(magicGradient.opacity(0.32), lineWidth: 10)
                .ignoresSafeArea()

            // Floating twinkling stars & sparkles
            VStack {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 14) {
                        Image(systemName: "sparkle")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(Color(red: 1.0, green: 0.86, blue: 0.35).opacity(twinkle ? 1.0 : 0.45))
                            .scaleEffect(twinkle ? 1.25 : 0.85)
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(Color.cyan.opacity(twinkle ? 0.45 : 0.95))
                            .padding(.leading, 14)
                    }
                    .padding(.leading, 16)

                    Spacer()

                    VStack(alignment: .trailing, spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(Color(red: 1.0, green: 0.86, blue: 0.35).opacity(twinkle ? 1.0 : 0.45))
                            .scaleEffect(twinkle ? 1.2 : 0.88)
                        Image(systemName: "sparkle")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Color.pink.opacity(twinkle ? 0.45 : 0.9))
                            .padding(.trailing, 14)
                    }
                    .padding(.trailing, 16)
                }
                .padding(.top, 168)

                Spacer()

                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color(red: 1.0, green: 0.86, blue: 0.35))
                        Text("Walt Disney World")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        LinearGradient(
                            colors: [Color.indigo.opacity(0.92), Color.purple.opacity(0.88)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(Color(red: 1.0, green: 0.86, blue: 0.35).opacity(0.85), lineWidth: 1.3)
                    )
                    .shadow(color: .purple.opacity(0.45), radius: 8, y: 2)
                    .opacity(twinkle ? 1.0 : 0.88)
                    .padding(.leading, 18)
                    .padding(.bottom, 20)

                    Spacer()
                }
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                twinkle = true
            }
        }
    }
}
