//
//  LayoutManager.swift
//  RailwayManager
//
//  Created by Phil Diggens on 27/07/2026.
//

import Foundation

actor LayoutManager {
    enum LayoutState {
        case dormant
        case running
        case ending
        case error
    }
    
    // Layout
    let layout: Layout
    
    // The trains that can be run
    let trains: TrainRoster
    
    // Active Routes
    private var routeOperators: [Train : RouteOperator] = [:]
    // The number of stop alls so far: routes and routines started before the latest one are abandoned
    private(set) var stopAllCount = 0

    // Handles for long-lived background tasks — stored so they can be cancelled
    private var backgroundTasks: [Task<Void, Never>] = []

    // Layout & state
    private(set) var layoutState: LayoutState = .dormant
    private let trackStateService: LayoutTrackStateService
    private nonisolated var trainController: LayoutTrainController { trackStateService.trainController }
    
    // Signal coordinator
    private let signalCoordinator: SignalCoordinator
    static let signalRefreshInterval: TimeInterval = 0.2
    
    // DCC Item States
    private let keepAliveInterval: TimeInterval = 3.0
    
    // Shutdown Delay
    private let shutdownDelay: TimeInterval = 10
    
    // Pending delayed shutdown - cancelled if a route starts during the delay
    private var shutdownTask: Task<Void, Never>? = nil

    // The amber LED is on: a route is in the warning state (a stalled train)
    private var isWarningLEDOn = false
    
    // MARK: Init
    init(layout: Layout, trains: TrainRoster) async throws {
        self.layout = layout
        self.trains = trains
        
        self.trackStateService = LayoutTrackStateService(layout: layout)
        self.signalCoordinator = SignalCoordinator()
        
        backgroundTasks = [eventLoopTask(), cbusEventTask(), keepAliveTask(), signalRefreshTask()]
        
        try await resetTrackState()
    }
    
    // MARK: Background tasks
    
    // Process layout events. Each event is dispatched into its own Task so the loop keeps consuming
    // new events without waiting for prior ones to complete. This is needed because some events
    // (e.g. didStartRoute) wait for DCC session state that only arrives via a later event (didGetSession).
    private func eventLoopTask() -> Task<Void, Never> {
        Task {
            let stream = await LayoutEventHub.shared.subscribe()
            for await event in stream {
                log.verbose("Event: \(event)")
                Task {
                    do {
                        try await self.processEvent(event)
                    } catch {
                        log.warning("Failed to process event \(event): \(error)")

                        // An application error means the layout state can't be trusted:
                        // go to the error state, which stops all trains
                        if case TrainError.applicationError = error, self.layoutState != .error {
                            log.error("Application error processing \(event): layout error")
                            try? await self.setState(.error)
                        }
                        do {
                            try await CBUSManager.shared.stopAllTrains()
                        } catch {
                            // Can't reach the command station: show the error (red LED)
                            // and try stopping trains individually rather than crashing
                            log.error("Emergency stop failed: \(error)")
                            try? await self.setState(.error)
                        }
                    }
                }
            }
        }
    }
    
    // Pass CBUS events on to the layout event hub
    private func cbusEventTask() -> Task<Void, Never> {
        Task {
            let stream = try! await CBUSManager.shared.CBUSEvents()
            for await event in stream {
                await LayoutEventHub.shared.publish(event)
            }
        }
    }
    
    // Send DCC keep-alives
    private func keepAliveTask() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                // Per-session failures are logged inside sendKeepAlives
                await self.trainController.sendKeepAlives()
                do {
                    try await Task.sleep(for: .seconds(self.keepAliveInterval))
                } catch {
                    break       // Cancelled
                }
            }
        }
    }
    
    // Refresh the signals while the layout is not dormant
    private func signalRefreshTask() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                do {
                    if layoutState != .dormant {
                        try await trackStateService.updateSignals()
                    }
                    try await Task.sleep(for: .seconds(LayoutManager.signalRefreshInterval))
                } catch is CancellationError {
                    break
                } catch {
                    log.error("Signal update error: \(error)")
                }
            }
        }
    }
    
    // The amber LED shows whether any route is in the warning state (a stalled train)
    private func updateWarningLED() async {
        var isWarning = false
        for routeOperator in routeOperators.values where await routeOperator.routeState == .warning {
            isWarning = true
            break
        }
        guard isWarning != isWarningLEDOn else { return }
        isWarningLEDOn = isWarning
        log.info("Warning LED \(isWarning ? "on: a train has stalled" : "off")")
        Led.setState(isWarning ? .on : .off, forColour: .amber)
    }

    // Abandon every route, for a stop all or before shutting down. The operators are kept, so that a late
    // sensor from one of their trains is ignored, until each train is given a new route
    private func abandonRoutes() async {
        stopAllCount += 1
        for routeOperator in routeOperators.values {
            await routeOperator.retire()
        }
    }
    
    // Set track state to dormant
    private func resetTrackState() async throws {
        try await setState(.dormant)
        
        // Reset block and point states
        try await trackStateService.reset()
        
        // Trains are still standing in their last known blocks. A conflict is only logged, so the reset completes
        for train in trains.trains {
            guard let block = try? await trainController.trainState(train).lastKnownBlock else { continue }
            let direction = (try? await trainController.trainDirection(train)) ?? .forward
            do {
                try await trackStateService.setStateForBlock(block, newState: .occupied(train, direction))
            } catch {
                log.error("Can't occupy block \(block) for train \(train.id) after reset: \(error)")
            }
        }
    }
    
    // Put an idle train in a block, at startup or after it has been moved by hand: free any other
    // blocks it holds and occupy this one. Throws if the train is running a route or the block is
    // held by another train
    func placeTrain(_ train: Train, in block: Block) async throws {
        if await isRunningRoute(train) {
            throw TrainError.trainAlreadyActive(train.id)
        }
        if let holder = try await trackStateService.trainForBlock(block), holder != train {
            throw TrainError.invalidBlockStateChange("Can't place train \(train.id) in block \(block): held by train \(holder.id)")
        }
        
        // Keep the train's direction if it has one
        let direction = (try? await trainController.trainDirection(train)) ?? .forward
        try await trainController.setTrainDirection(train, direction: direction)
        
        for otherBlock in layout.blocks where otherBlock != block {
            if try await trackStateService.trainForBlock(otherBlock) == train {
                try await trackStateService.setStateForBlock(otherBlock, newState: .vacant)
            }
        }
        try await trainController.setTrainState(train, state: .idle(block))
        try await trackStateService.setStateForBlock(block, newState: .occupied(train, direction))
        
        log.info("Train \(train.id) placed in block \(block)")
    }

    // The block the train was last known to be in, nil if not known
    func trainBlock(_ train: Train) async -> Block? {
        try? await trainController.trainState(train).lastKnownBlock
    }

    func runRoute(route: Route, train: Train) async throws {
        // The train must be in the route's start block
        guard let trainBlock = await trainBlock(train) else {
            throw TrainError.invalidRoute("Route \(route.id): position of train \(train.id) not known; place it with tb")
        }
        
        // A train that stopped in an alternative to the start block (a previous route's end block was taken)
        // runs the route from where it is, so the route is validated and run with that block as its start
        var route = route
        if trainBlock != route.startBlock {
            guard layout.endBlocks(for: route.startBlock).contains(trainBlock) else {
                throw TrainError.invalidRoute("Route \(route.id) starts from \(route.startBlock) but train \(train.id) is in \(trainBlock)")
            }
            log.info("Route \(route.id) starts from \(route.startBlock): train \(train.id) is in the alternative block \(trainBlock), so starting from there")
            route = Route(id: route.id, startBlock: trainBlock, segments: route.segments, initialDCCDirection: route.initialDCCDirection)
        }
        let startBlock = route.startBlock
        
        // Throws if there are no segments or a segment has no path from where it starts
        try route.validate(in: layout)
        
        // Reject a route that takes the train round a loop too short for it
        try route.checkLoopLengths(for: train, in: layout)
        
        // Reuse the train's route operator if it has one (it must not be running a route), otherwise create one
        let routeOperator: RouteOperator
        if let existingOperator = routeOperators[train], await !existingOperator.isRetired {
            if await isRunningRoute(train) {
                throw TrainError.trainAlreadyActive(train.id)
            }
            routeOperator = existingOperator
        } else {
            log.debug("Creating route operator for train \(train.name) (\(train))")
            routeOperator = RouteOperator(
                route: route,
                train: train,
                layout: layout,
                stateService: trackStateService,
                trainController: trainController
            )
            routeOperators[train] = routeOperator
        }
        
        // The error state can't be left, so a route would not be run properly
        guard layoutState != .error else {
            throw TrainError.invalidRoute("Route \(route.id): the layout is in the error state; restart RailwayManager")
        }
        
        log.info("Route \(route.id) running with train \(train.name)")

        // OK all looking good
        try await setState(.running)
        
        try await routeOperator.resetRoute(route: route, startBlock: startBlock)
        
        await LayoutEventHub.shared.publish(.didStartRoute(train))
    }
    
    // Run a route and return when the train has finished it, or the route is abandoned by a stop all
    // (stopAllCount changes from that given); throws if it fails to start or ends in error
    func runRouteAndWait(route: Route, train: Train, unlessStoppedSince stops: Int) async throws {
        // Subscribe before starting so the end event cannot be missed
        let events = await LayoutEventHub.shared.subscribe()
        guard stopAllCount == stops else { return }
        try await runRoute(route: route, train: train)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await event in events where event == .didEndRoute(train) { return }
            }
            // A failed or abandoned route publishes no event, so watch for the error state and a stop all
            group.addTask { [self] in
                while await stopAllCount == stops {
                    if let routeOperator = await routeOperators[train],
                       case .error(let error) = await routeOperator.routeState {
                        throw error
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            try await group.next()
            group.cancelAll()
        }
    }

    // MARK: Route operators

    // The train's route operator: one is created when the train first runs a route
    private func routeOperator(for train: Train) throws -> RouteOperator {
        guard let routeOperator = routeOperators[train] else {
            throw TrainError.applicationError("No route operator for train \(train)")
        }
        return routeOperator
    }
    
    // The train is running a route (one is starting, active or ending)
    private func isRunningRoute(_ train: Train) async -> Bool {
        guard let routeOperator = routeOperators[train] else { return false }
        return await !routeOperator.routeState.isInactive
    }
    
    // Any train is running a route
    private func hasActiveRoutes() async -> Bool {
        for train in routeOperators.keys {
            if await isRunningRoute(train) { return true }
        }
        return false
    }
    
    // MARK: Layout state
    
    func setState(_ newState: LayoutState) async throws {
        if self.layoutState == .error {
            log.error("Layout in error state, cannot update")
            return
        }

        switch newState {
        case .dormant:
            if self.layoutState == .dormant {
                log.verbose("No change to dormant state: ignored")
                break           // Ignore
            }
            
            log.verbose("Layout shutting down in \(shutdownDelay)s")
            
            // Schedule the shutdown: a route started during the delay cancels it
            shutdownTask?.cancel()
            shutdownTask = Task {
                do {
                    try await Task.sleep(for: .seconds(self.shutdownDelay))
                } catch {
                    return          // Cancelled: a new route started
                }
                await self.completeShutdown()
            }
            return                  // State becomes dormant when the shutdown completes
            
        case .running:
            // Cancel any pending shutdown
            shutdownTask?.cancel()
            shutdownTask = nil
            
            if layoutState == .running {
                log.error("State change to running ignored")
                return
            }
            
            Led.setState(.off, forColour: .blue)
            Led.setState(.on, forColour: .green)

        case .ending:
            Led.setState(.slowFlash, forColour: .green)

        case .error:
            Led.setState(.off, forColour: .green)
            Led.setState(.off, forColour: .blue)
            Led.setState(.on, forColour: .red)
            await trainController.haltAllTrains()
        }
        
        self.layoutState = newState
    }
    
    // Complete a delayed transition to dormant: stop everything and turn off the signals
    private func completeShutdown() async {
        // A route may have started, or an error occurred, while the shutdown was pending
        guard !Task.isCancelled, layoutState != .error, layoutState != .dormant else { return }
        
        Led.setState(.on, forColour: .blue)
        Led.setState(.off, forColour: .red)
        Led.setState(.off, forColour: .green)

        await trainController.stopAllTrains()
        await updateWarningLED()

        layoutState = .dormant
        shutdownTask = nil

        for signal in layout.signals {
            try? await trackStateService.setSignalState(signal, home: .off, distant: .off)
            try? await Task.sleep(for: .milliseconds(100))
        }
        
        log.info("Layout is now dormant")
    }
    
    // MARK: Process track level events
    func processEvent(_ event: LayoutEvent) async throws {
        switch event {
        case .didStartRoute(let train):
            try await routeOperator(for: train).handleStartRouteEvent()
            
        case .didFreeResource(let resource):
            try await freeResource(resource)
            
        case .didSetSensor(let sensorAddress, let sensorOrientation):
            try await sensorSet(sensorAddress, orientation: sensorOrientation)
            await updateWarningLED()        // Entering a new block clears a stall
            
        case .didEndTimer(let train, let timer):
            try await routeOperator(for: train).handleTimerEnded(timer)

        case .didDetectStall(let train, let watch):
            try await routeOperator(for: train).handleStallTimeout(watch)
            await updateWarningLED()
            
        case .didPushButton(let button):
            try await buttonPushed(button)
            
        case .didEndRoute(let train):
            try await routeEnded(train)
            await updateWarningLED()
            
        // Stop trains and reset track state
        case .stopAllTrainsResetTrack:
            await abandonRoutes()       // First, so no route can move a train once it is stopped
            await trainController.stopAllTrains()
            await updateWarningLED()
            try await resetTrackState()
            
        // A lost broker can't be used to stop the trains, so a train state that can't be published is
        // an application error: the layout goes to the error state
        case .didFailToPublishTrainState:
            throw TrainError.applicationError("MQTT publish failed for train state")
            
        // DCC management
        case .didGetSession(session: let session, address: let address):
            await trainController.activateSession(session, forAddress: address)
            
        case .didReceiveDCCError(code: let code, data1: let data1, data2: let data2):
            try await trainController.handleDCCError(code: code, data1: data1, data2: data2)
            
        default:        // Ignore
            break
        }
    }
    
    // A track resource has been freed: free a block's points, or reset a point, then pass it on to the
    // route operators in case any are waiting for it
    private func freeResource(_ resource: TrackResource) async throws {
        switch resource {
        case .block(let block):
            // Free any points associated with this route
            // Points are blocked only when required and set
            // Free any points associated with this block (and associated conflicting points)
            for point in layout.points {
                if await trackStateService.associatedBlockForPoint(point) == block {
                    await LayoutEventHub.shared.publish(.didFreeResource(.point(point)))
                    // Wait otherwise all points set at once causing potential short
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            
        case .point(let point):
            try await trackStateService.setReservedTrainForPoint(point, to: nil, associatedStartBlock: nil)
            // If point has been freed and it has a default value reset to that value
            try await trackStateService.setDefaultPositionforPoint(point)
        }
        
        // Send the event to route operators to check if any are waiting for the resource
        for routeOperator in routeOperators.values {
            try await routeOperator.handleFreedResource(resource)
        }
    }
    
    // A sensor has been set: pass it to the route operator of the train in the sensor's block
    private func sensorSet(_ sensorAddress: Int, orientation: SensorEventOrientation) async throws {
        // Nothing is running while dormant, so a report means nothing: at startup sensors report their state,
        // possibly before the trains are placed (e.g. a train standing on one), and trains may be moved by hand
        if layoutState == .dormant {
            log.info("Sensor \(sensorAddress) \(orientation) set while dormant: ignored")
            return
        }
        
        guard let sensor = layout.sensor(sensorAddress) else { throw TrainError.invalidSensor(sensorAddress) }
        
        // Find the train in the sensor block
        guard let train = try await trackStateService.trainForBlock(sensor.location.block) else {
            // An unexpected sensor while the layout is live means the track state can't be trusted:
            // go to the error state, which stops all trains
            if layoutState != .error {
                log.error("Sensor \(sensor) set but no train in block \(sensor.location.block): layout error, stopping all trains")
                try await setState(.error)
                return
            }
            throw TrainError.applicationError("Sensor \(sensor) set but no train in block \(sensor.location.block)")
        }
        
        try await routeOperator(for: train).handleSensorSet(sensor, orientation: orientation)
    }
    
    private func buttonPushed(_ button: Int) async throws {
        log.info("Button \(button) pressed")
        switch button {
        case 1:
            // Run default route
            break
            
        case 2:     // disconnect MQTT
            try await MQTTManager.shared.disconnect()

        case 3:
            // Stop all trains & shut down
            await abandonRoutes()
            await completeShutdown()
            try? await MQTTManager.shared.disconnect()
            
            // Print sensor stats
            if !GlobalOptions.noCBUS {
                await CBUSManager.shared.printSensorStats()
            }
            
            try await Task.sleep(for: .seconds(1))      // Allow time to print stats
            
            exit(0)
            
        case 5:     // Touch sensor
            break
            
        default:
            log.error("Unknown button \(button) pressed")
        }
    }
    
    // A train has finished its route: go dormant once no train is running one
    private func routeEnded(_ train: Train) async throws {
        log.info("Train \(train) ended")

        if await !hasActiveRoutes() {
            log.info("No active route operators: setting dormant state")
            try await setState(.dormant)
        }
    }
    
    // Read-only view of the track and train states (for the test simulator)
    func trackSnapshot() async -> LayoutTrackSnapshot {
        await trackStateService.snapshot()
    }

    // The orientation of the sensor event set by the front or rear of the train, given its DCC direction
    // (the inverse of LayoutTrainController.trainSensorLocationForOrientation)
    func sensorOrientation(of end: TrainSensor, for train: Train) async throws -> SensorEventOrientation {
        let isFrontMagnet = try await trainController.dccDirection(train) == .forward ? end == .front : end == .rear
        return isFrontMagnet ? train.trainFrontSensorOrientation : train.trainRearSensorOrientation
    }

    func printStatus() async {
        await trackStateService.printStatus()
    }
}
