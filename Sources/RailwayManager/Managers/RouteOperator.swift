//
//  RouteOperator.swift
//  
//
//  Created by Phil Diggens on 20/10/2024.
//

import Foundation

enum RouteState: Equatable {
    case dormant
    case starting           // Start sequence in progress
    case active
    case ending
    case ended
    case error(TrainError)
    
    var isInactive: Bool {
        switch self {
        case .dormant, .ended:      true
        default:                    false
        }
    }
}

actor RouteOperator {
    let train: Train            // RouteOperator : Train is 1:1 mapping
    var route: Route
    let layout: Layout
    let stateService: LayoutTrackStateService
    let trainController: LayoutTrainController
    
    // Where the operator is in running the route: the one record of its control state.
    // Set before any await, as events are processed during a wait: a handler resuming after one
    // must allow for a phase changed meanwhile (e.g. not move a train that has since been stopped)
    private enum Phase: Equatable {
        case dormant                                    // No route: never run, or abandoned by a stop all
        case starting                                   // Start functions running, train stopped
        case departing                                  // Start sequence done: reserving the first path item
        case running(PathItem)                          // Front item reserved, train moving
        case waitingForResource(TrackResource, PathItem, stopped: Bool)  // Path item blocked: stopping (at the block end) or stopped
        case arriving                                   // Front entered the block it stops in: setting block states
        case approachingStop(Sensor, WaitTime, endsRoute: Bool)  // Heading for the stop sensor
        case runningToEnd                               // Last segment has no wait: ends at the next sensor in its end block
        case stopping(Sensor, endsRoute: Bool)          // Stop claimed: running on past the sensor by its stop delay
        case stoppedAtSensor(Sensor)                    // Stopped at a segment end for its wait time
        case finishing                                  // Stopped at the route end: freeing blocks, stop functions, session
        case ended
        case error(TrainError)

        var routeState: RouteState {
            switch self {
            case .dormant:                                  .dormant
            case .starting:                                 .starting
            case .departing, .running, .waitingForResource, .arriving, .stoppedAtSensor,
                 .approachingStop(_, _, endsRoute: false), .stopping(_, endsRoute: false):
                                                            .active
            case .approachingStop(_, _, endsRoute: true), .stopping(_, endsRoute: true),
                 .runningToEnd, .finishing:                 .ending
            case .ended:                                    .ended
            case .error(let error):                         .error(error)
            }
        }

        // The train is moving (or has been told to): a new speed may be commanded
        var isTrainMoving: Bool {
            switch self {
            case .running, .waitingForResource(_, _, stopped: false), .arriving, .approachingStop,
                 .runningToEnd, .stopping:
                true
            default:
                false
            }
        }

        // The train is slowing to stop: at a sensor, or at the end of its block for a resource
        var isStopping: Bool {
            switch self {
            case .waitingForResource(_, _, stopped: false), .approachingStop, .stopping:    true
            default:                                                                        false
            }
        }

        // The front has entered the block it stops in for the front item: a repeated pulse of the block's
        // start sensor must not do it again
        var hasArrivedToStop: Bool {
            switch self {
            case .arriving, .approachingStop, .stopping, .stoppedAtSensor, .finishing, .ended:  true
            default:                                                                            false
            }
        }
    }

    private var phase: Phase = .dormant {
        didSet {
            if routeState != oldValue.routeState {
                log.info("\(rd): Route state now \(routeState)")
            }
        }
    }

    // Change the phase, unless the operator has been retired
    private func setPhase(_ newPhase: Phase) {
        guard !isRetired else { return }
        phase = newPhase
    }

    // Operator State
    var routeState: RouteState { phase.routeState }

    // Train state
    private var lastCommandedTrainSpeed: TrainSpeed = .stop
    // Set by a stop all: the operator takes no further action, including any it was part way through
    private(set) var isRetired = false
    
    // The segment the front of the train is on, and the path item it is on (nil before the route starts).
    // Each path item is worked out as the front reaches the block before it.
    private var frontSegmentIndex: Int = 0
    private var frontItem: PathItem? = nil
    // The block the current segment ends in: its toBlock, or an alternative if that is held by another
    // train (chosen with each path item). The front item leads into it at the end of the segment
    private var frontItemEndBlock: Block? = nil
    // The block the train starts the route from, where it was when the route was run
    private var startBlock: Block? = nil
    // The path items the front has moved on to that the rear has not yet cleared, oldest first:
    // the rear of the train is on the first
    private var rearItems: [PathItem] = []

    var rd: String {
        "R\(train.id)"
    }
    
    init(route: Route,
         train: Train,
         layout: Layout,
         stateService: LayoutTrackStateService,
         trainController: LayoutTrainController,
        ) {
        self.route = route
        self.train = train
        self.layout = layout
        self.stateService = stateService
        self.trainController = trainController
    }
    
    // Abandon the route for good (stop all). Handlers waiting part way through a step return without acting,
    // as the train may since have been stopped, moved or given a route by a new operator
    func retire() {
        isRetired = true
        startSequenceTask?.cancel()
        phase = .dormant
    }
    
    // Wait part way through a route step: false if the operator was retired meanwhile
    private func pause(for duration: Duration) async throws -> Bool {
        try await Task.sleep(for: duration)
        return !isRetired
    }
    
    // MARK: - Current position accessors
    private var currentSegment: Segment {
        route.segments[frontSegmentIndex]
    }
    
    private var currentSegmentIsLast: Bool {
        frontSegmentIndex == route.segments.count - 1
    }
    
    // The front is in (or heading for) the segment's end block, and the segment stops as soon as the
    // train is wholly in it: the stop is made when the rear passes the start of the block
    private var isStoppingOnEntry: Bool {
        frontItem != nil && frontItem?.toBlock == frontItemEndBlock && currentSegment.stopAt == .entered
    }
    
    // MARK: - Route lifecycle
    
    func resetRoute(route: Route, startBlock: Block) async throws {
        // Check no active route. Function throws if not
        try await validStateForStart(route: route)
        
        self.route = route
        self.startBlock = startBlock
        
        // Request DCC session if necessary
        try await trainController.requestSession(for: train)
        
        // Update the block and train status
        try await trainController.setTrainDirection(train, direction: route.initialDirection)
        if let initialDCCDirection = route.initialDCCDirection {
            await trainController.setTrainFacing(train, dccDirection: initialDCCDirection, travelling: route.initialDirection)
        }
        try await setTrainState(.idle(startBlock))
        try await stateService.setStateForBlock(startBlock, newState: .occupied(train, route.initialDirection))
        
        // The first path item is worked out at route start
        frontSegmentIndex = 0
        frontItem = nil
        frontItemEndBlock = nil
        rearItems = []

        try await LayoutEventHub.shared.publish(.didOccupyBlock(startBlock, train))

        log.info("\(rd): \(route): reset complete")
    }
    
    // MARK: - Train commands
    
    // The train's travel direction in a block, which differs from the train's direction part-way
    // round a reversing loop. The block should be held by this train (its block state records the
    // direction); if not, fall back to the train's direction.
    private func travelDirection(in block: Block) async throws -> BlockDirection {
        if let blockState = await stateService.blockState(block),
           blockState.train == train, let direction = blockState.direction {
            return direction
        }
        return try await trainController.trainDirection(train)
    }
    
    // Calculate the correct speed for the train in specified block based on the current track conditions
    private func setTrainSpeed(inBlock: Block) async throws {
        var newSpeed: TrainSpeed = lastCommandedTrainSpeed
        
        // TODO: set delay based on block length and last commanded speed
        
        var delay: TimeInterval = 0
        
        // If the train is stopping speed is slow
        if phase.isStopping {
            newSpeed = .slow
        } else {
            // If no block exit speed is slow
            let blockDirection = try await travelDirection(in: inBlock)
            if [.noExit, .none].contains(inBlock.blockExit[blockDirection]) {
                newSpeed = .slow
            } else {
                // Set speed according to signal state
                if let endSignal = layout.endSignalForBlock(inBlock, direction: blockDirection) {
                    let blockEndSignalState = try await stateService.signalState(endSignal)
                    switch blockEndSignalState {
                    case (.stop, _):
                        newSpeed = .slow        // Home state stop
                        delay = 3
                    case (.left, _), (.right, _):
                        newSpeed = .normal      // Transitioning over points
                        delay = 3
                    case (_, .stop):
                        newSpeed = .normal      // Remote stop
                        delay = 0
                    default:
                        newSpeed = .fast
                        delay = 0
                    }
                } else {
                    // No signal at the block exit: run at normal speed (on sight)
                    newSpeed = .normal
                }
            }
        }
        
        if newSpeed != lastCommandedTrainSpeed {
            let trainDirection = try await trainController.trainDirection(train)
            // No await between this check and recording the new speed
            guard phase.isTrainMoving else {
                log.verbose("\(rd): Not commanding \(newSpeed) speed: train \(train) has been stopped")
                return
            }
            log.info("Train speed is \(newSpeed) \(trainDirection) (was \(lastCommandedTrainSpeed))")
            lastCommandedTrainSpeed = newSpeed
            
            try await trainController.setSpeedforTrain(train, speed: lastCommandedTrainSpeed, delay: delay)
        }
    }
    
    // Stop the train immediately. The caller has already set a phase in which the train is stopped
    private func stopTrain() async throws {
        log.info("Train \(train) stopped (was \(lastCommandedTrainSpeed))")

        // Record the stop so the next speed calculation always sends a fresh command
        lastCommandedTrainSpeed = .stop
        try await trainController.setSpeedforTrain(train, speed: .stop)
    }

    // Stop the train and wait for the resource to be freed before moving on to the path item
    private func stopForResource(_ resource: TrackResource, item: PathItem) async throws {
        setPhase(.waitingForResource(resource, item, stopped: true))
        try await stopTrain()
        try await setTrainState(.stoppedForResource(resource, item))
    }

    // Publish the train's runtime state. The phase, set by the caller before any await, is what the operator acts on
    private func setTrainState(_ state: TrainRuntimeState) async throws {
        guard !isRetired else { return }
        try await trainController.setTrainState(train, state: state)
    }
    
    // Switch a start or stop function, then wait for its delay before the next one
    private func runFunction(_ function: Int, delay: TimeInterval, latching: FunctionLatching?) async throws {
        switch latching {
        case .on:
            try await trainController.setTrainFunction(train: train, function: function, on: true)
            try await Task.sleep(for: .seconds(delay))
        case .off:
            try await trainController.setTrainFunction(train: train, function: function, on: false)
            try await Task.sleep(for: .seconds(delay))
        case nil:
            try await trainController.setTrainFunction(train: train, function: function, on: true)
            try? await Task.sleep(for: .seconds(delay))
            try await trainController.setTrainFunction(train: train, function: function, on: false)
            try Task.checkCancellation()        // Still switched off if the wait was cancelled
        }
    }
    
    // MARK: - Route start sequence
    
    // In-progress start sequence - runs in its own task so its delays do not block event processing
    private var startSequenceTask: Task<Void, Never>? = nil
    
    // Execute the train's start functions (e.g. sounds) in order, waiting for each
    // function's delay before the next, then move off
    private func runStartSequence() async {
        defer { startSequenceTask = nil }
        
        do {
            for startFunction in train.startFunctions {
                log.verbose("\(rd): Start function \(startFunction.function) for train \(train.id)")
                try await runFunction(startFunction.function, delay: startFunction.delay, latching: startFunction.latching)
            }
            
            // Start sequence complete: sensor events are processed from here on
            guard !isRetired else { return }
            try await dispatch(.startSequenceDone)
        } catch is CancellationError {
            // Route was cancelled during the start sequence: nothing to do
        } catch {
            log.error("\(rd): Route start failed: \(error)")
            setPhase(.error(error as? TrainError ?? .applicationError("Route start failed: \(error)")))
        }
    }
    
    // MARK: - Start route processing
    
    // Process the track event and execute route commands if able based on the layout state
    // Sensor set events are dispatched to handleSensorSet() from the layout manager
    func handleStartRouteEvent() async throws {
        guard !isRetired else { return }
        guard routeState.isInactive else {
            throw TrainError.trainAlreadyActive(train.id)
        }
        
        log.info("\(rd): Starting route for train \(train.id) (\(train.name))")
                
        // Train will be commanded to move when first transition is clear
        // Trigger processing for this block being occupied
        
        try await dispatch(.start)
    }

    // Mark the start block occupied, stop the train and run the start sequence
    private func startRoute() async throws {
        guard let startBlock else { throw TrainError.noStartBlockForRoute(route.id) }
        try await stateService.setStateForBlock(startBlock, newState: .occupied(train, route.initialDirection))
        
        setPhase(.starting)
        
        // Set the direction and stop the train
        try await trainController.setTrainDirection(train, direction: route.initialDirection)
        try await trainController.setSpeedforTrain(train, speed: .stop)
        
        // Run the start sequence in its own task so that the delays between
        // start functions do not block event processing for other trains
        startSequenceTask = Task {
            await self.runStartSequence()
        }
    }
    
    // MARK: - Sensor event handling
    
    // Dispatch a sensor event based on which end of the train tripped it and where it sits on the current path
    func handleSensorSet(_ sensor: Sensor, orientation: SensorEventOrientation) async throws {
        guard !isRetired else {
            log.info("\(rd): Route abandoned: sensor \(sensor) ignored")
            return
        }
        
        let trainSensor =
            try await trainController.trainSensorLocationForOrientation(train: train, orientation: orientation)

        // Start/end of block depends on the train's travel direction in the sensor's block
        let sensorBlockDirection = try await travelDirection(in: sensor.block)
        let isStartOfBlock = sensor.location.isStart(sensorBlockDirection)
        let isEndOfBlock = sensor.location.isEnd(sensorBlockDirection)
        
        let startEndText = isStartOfBlock ? "start" : isEndOfBlock ? "end" : "mid"
        log.info("Sensor \(sensor) \(orientation) set at \(startEndText) of block \(sensor.block) for train \(train) ")
        
        switch trainSensor {
        case .front:    try await dispatchFrontSensor(sensor, isStartOfBlock: isStartOfBlock, isEndOfBlock: isEndOfBlock)
        case .rear:     try await dispatchRearSensor(sensor, isStartOfBlock: isStartOfBlock)
        }
    }

    // The front of the train has set a sensor: turn it into route events by where it is on the front item
    private func dispatchFrontSensor(_ sensor: Sensor, isStartOfBlock: Bool, isEndOfBlock: Bool) async throws {
        guard let frontItem else { return }      // Route not started
        if sensor.block == frontItem.toBlock {
            if isStartOfBlock {
                try await dispatch(.frontEnteredToBlock(sensor))
            }
            // A .single sensor is both start and end, so it gives both events, in this order:
            // entering the block sets up any stop that the sensor in the block then acts on
            if isEndOfBlock || !isStartOfBlock {
                try await dispatch(.frontInToBlock(sensor, isEndOfBlock: isEndOfBlock))
            }
        } else if isEndOfBlock && sensor.block == frontItem.fromBlock {
            // The front item has not moved on, likely because of a resource conflict
            try await dispatch(.frontAtFromBlockEnd(sensor, frontItem))
        }
    }

    // The rear of the train has set a sensor: turn it into route events by where it is on the rear item
    private func dispatchRearSensor(_ sensor: Sensor, isStartOfBlock: Bool) async throws {
        guard let rearItem = rearItems.first else { return }     // Rear has cleared every item so far
        if isStartOfBlock && sensor.block == rearItem.toBlock {
            // There could be more than 1 vacating block, only vacate the one where the sensor is
            try await dispatch(.rearEnteredToBlock(sensor, rearItem))
        }

        // The rear passing the start of the end block: the train is wholly in it
        if isStartOfBlock && isStoppingOnEntry && sensor.block == frontItemEndBlock {
            try await dispatch(.rearEnteredEndBlock(sensor))
        }
    }

    // MARK: - Route events

    // Something that has happened to the route: from a sensor, the layout or the operator's own steps
    private enum RouteEvent {
        case start                                          // Run the route: start sequence, then move off
        case startSequenceDone                              // Start functions finished
        case frontEnteredToBlock(Sensor)                    // Front at the start of the front item's toBlock
        case frontInToBlock(Sensor, isEndOfBlock: Bool)     // Front at a sensor in the toBlock that is not only a start sensor
        case frontAtFromBlockEnd(Sensor, PathItem)          // Front at the end of the front item's fromBlock
        case rearEnteredToBlock(Sensor, PathItem)           // Rear at the start of the rear item's toBlock: its fromBlock is clear
        case rearEnteredEndBlock(Sensor)                    // Rear at the start of the end block, stopping on entry: train wholly in it
        case resourceFreed(TrackResource)                   // A track resource another train held is free
    }

    // Process a route event
    private func dispatch(_ event: RouteEvent) async throws {
        switch event {
        case .start:
            try await startRoute()
        case .startSequenceDone:
            setPhase(.departing)
            try await processOccupiedRouteBlock()
        case .frontEnteredToBlock:
            try await processOccupiedRouteBlock()
        case .frontInToBlock(let sensor, let isEndOfBlock):
            try await checkForTrainStop(sensor, byRear: false, isEndOfBlock: isEndOfBlock)
        case .frontAtFromBlockEnd(let sensor, let item):
            try await handleFrontAtFromBlockEnd(sensor, pathItem: item)
        case .rearEnteredToBlock(_, let item):
            try await processVacatedBlock(item.fromBlock)
        case .rearEnteredEndBlock(let sensor):
            try await checkForTrainStop(sensor, byRear: true, isEndOfBlock: false)
        case .resourceFreed(let resource):
            try await retryForFreedResource(resource)
        }
    }

    // check if we should stop at this sensor at a segment end.
    // isEndOfBlock is only used for a front sensor
    private func checkForTrainStop(_ sensor: Sensor, byRear: Bool, isEndOfBlock: Bool) async throws {
        // A segment that stops once the train is wholly in its end block stops when the rear passes the
        // start sensor. The front reaching the end of the block first means the train is longer than the
        // block: stop there instead. Any other front sensor is ignored
        var isLongTrainStop = false
        if isStoppingOnEntry && !byRear {
            // A .single sensor is also the start sensor: wait for the rear to pass it
            guard isEndOfBlock, !sensor.location.isSingle else { return }
            log.warning("\(rd): Train \(train) reached the end of block \(sensor.block) before it was wholly in it: stopping")
            isLongTrainStop = true
        }
        
        // A sensor can pulse more than once as a train passes it: the stop is claimed by moving to .stopping
        // before any await, so it is made only once
        switch phase {
        case .approachingStop(_, _, endsRoute: true), .runningToEnd:
            // The last block of the route: any sensor in it ends the route
            setPhase(.stopping(sensor, endsRoute: true))
            try await endRoute(atSensor: sensor)

        case .stopping(_, endsRoute: true), .finishing:
            log.verbose("\(rd): Already stopping, ignoring sensor \(sensor)")

        case .approachingStop(let stopSensor, let timer, endsRoute: false) where sensor == stopSensor || isLongTrainStop:
            // Stop at this sensor for the segment's wait time
            setPhase(.stopping(stopSensor, endsRoute: false))
            guard try await stopAfterDelay(for: stopSensor, stoppedPhase: .stoppedAtSensor(sensor)) else { return }
            try await setTrainState(.stoppedAtSensor(sensor))

            guard try await pause(for: .seconds(timer.timeInterval)) else { return }

            log.verbose("Timer ends for \(train)")

            // Now move on starting with request for the next track resource
            try await processNextFrontPathItem()

        case .stopping(let stopSensor, endsRoute: false) where sensor == stopSensor || isLongTrainStop:
            log.verbose("\(rd): Already stopping, ignoring sensor \(sensor)")

        default:
            break
        }
    }

    // Cleanup at end of route after last sensor has been set
    private func endRoute(atSensor: Sensor) async throws {
        // TODO: add stopping event after timer instead of sleep
        guard try await stopAfterDelay(for: atSensor, stoppedPhase: .finishing) else { return }
        try await setTrainState(.idle(atSensor.location.block))
        
        // Free any resources owned by this train except the block with the sensor that it has stopped at
        // Setting the block state will trigger an event to free associated points
        for block in layout.blocks.filter({ $0 != atSensor.location.block }) {
            if try await stateService.trainForBlock(block) == train {
                try await stateService.setStateForBlock(block, newState: .vacant)
            }
        }
        // Every block but the stop block is now free, so no rear item has a block left to vacate: a later
        // rear sensor event (a short train, or a .single sensor tripped by both ends) must not free them again
        rearItems.removeAll()
        
        if let waitTime = currentSegment.waitTime {
            guard try await pause(for: .seconds(waitTime.timeInterval)) else { return }
        }
        
        // Run the train's stop functions (e.g. sounds, light off) in order, waiting for each function's delay
        for stopFunction in train.stopFunctions {
            log.verbose("\(rd): Stop function \(stopFunction.function) for train \(train.id)")
            try await runFunction(stopFunction.function, delay: stopFunction.delay, latching: stopFunction.latching)
            guard !isRetired else { return }
        }
        
        guard try await pause(for: .milliseconds(100)) else { return }
        
        // End the DCC session
        try await trainController.releaseSession(for: train)

        setPhase(.ended)
        await LayoutEventHub.shared.publish(.didEndRoute(train))
    }

    // Stop the train once it has run on past the stop sensor by the sensor's stop delay, moving to the
    // stopped phase as it is stopped. False, without stopping it, if the operator was retired during the delay
    private func stopAfterDelay(for sensor: Sensor, stoppedPhase: Phase) async throws -> Bool {
        let delay = stopDelay(sensor: sensor)
        if delay > 0 {
            guard try await pause(for: .seconds(delay)) else { return false }
        }
        setPhase(stoppedPhase)
        try await stopTrain()
        return true
    }
    
    // Return the delay before stopping for the train at this sensor
    // (the same in either direction: a station stop is half a train length past the station sensor)
    private func stopDelay(sensor: Sensor) -> TimeInterval {
        switch sensor.location {
        case .station:
            // We need to stop after half a train length
            let speed = Double(train.speeds.setting(for: lastCommandedTrainSpeed)?.speed ?? 10)
            let length = Double(train.length) / 2
            
            let delay = length / speed
            
            log.debug("Delay is \((delay*100).rounded()/100) for length \(length) and speed \(speed)")
            
            return delay
            
        default:
            return 0                // No delay
        }
    }
    
    private func handleFrontAtFromBlockEnd(_ sensor: Sensor, pathItem: PathItem) async throws {
        // The front of the train is at the end of the from block
        // Check if we should stop
        switch phase {
        case .waitingForResource(let trackResource, _, stopped: false):
            // Stop and wait as this is the end of a block
            try await stopForResource(trackResource, item: pathItem)
            
        default:
            // Nothing to do, the train is not stopping at the end of this block
            // Set the block state to vacating
            try await stateService.setStateForBlock(sensor.block, newState: .vacating(train, pathItem.fromDirection))
        }
    }
    
    // A track resource has been freed: resume if it is the one we are waiting for, or if waiting to
    // enter the segment's end block and the freed block is one the segment can end in
    func handleFreedResource(_ trackResource: TrackResource) async throws {
        guard !isRetired else { return }
        try await dispatch(.resourceFreed(trackResource))
    }

    private func retryForFreedResource(_ trackResource: TrackResource) async throws {
        switch phase {
        case .waitingForResource(let awaitedResource, _, _):
            guard let waitingItem = frontItem else { break }
            let isAwaited = awaitedResource == trackResource
            var isFreedEndBlock: Bool {
                guard case .block(let block) = trackResource, waitingItem.toBlock == frontItemEndBlock else { return false }
                return layout.endBlocks(for: currentSegment.toBlock).contains(block)
            }
            guard isAwaited || isFreedEndBlock else { break }
            log.verbose("\(rd): Have \(isAwaited ? "expected" : "end block") resource \(trackResource)")
            
            // Work the item out again, as a path round other trains, or to another end block, may now be clear.
            // Nothing was reserved for the waiting item, so it can simply be replaced.
            let (item, endBlock) = try await pathItem(from: waitingItem.fromBlock, direction: waitingItem.fromDirection,
                                                      segmentIndex: frontSegmentIndex)
            guard frontItem == waitingItem else { return }      // Moved on while finding the path
            guard isAwaited || item != waitingItem else { return }      // Still waiting for the same resource
            frontItem = item
            frontItemEndBlock = endBlock
            if rearItems.last == waitingItem {
                rearItems[rearItems.count - 1] = item
            }
            
            try await resumeWithPathItem(item)

        default:
            break
        }
    }
    
    // MARK: - Path item processing
    
    // The train has occupied the toBlock on the current path item
    private func processOccupiedRouteBlock() async throws {
        
        // At route start there is no path item yet: just execute the first command.
        // The train is stationary and only moves off once the first path item is reserved
        guard let frontItem else {
            try await processNextFrontPathItem()
            return
        }
        
        // We are stopping in toBlock if this is the end of the segment and a wait time has been defined
        let stopWaitTime = frontItem.toBlock == frontItemEndBlock ? currentSegment.waitTime : nil
        if stopWaitTime != nil {
            guard !phase.hasArrivedToStop else {
                log.verbose("\(rd): Already arrived in block \(frontItem.toBlock), ignoring repeated sensor")
                return
            }
            setPhase(.arriving)      // Set before any await, as a repeat can arrive during one
        }

        // Set the state on the vacating block and the occupied block
        try await stateService.setStateForBlock(frontItem.fromBlock, newState: .vacating(train, frontItem.fromDirection))
        try await stateService.setStateForBlock(frontItem.toBlock, newState: .occupied(train, frontItem.toDirection))
        
        // Crossing a loop closure flips the block orientation: the train's travel direction and facing
        // both change, so the DCC direction (and front/rear sensor detection) stays the same
        if frontItem.fromDirection != frontItem.toDirection {
            try await trainController.crossOrientationChange(train)
        }
        
        // If not stopping in this block just carry on
        guard let waitTime = stopWaitTime else {
            try await processNextFrontPathItem()
            return
        }
        
        // We are stopping in toBlock
        
        let stopSensor = try self.stopSensor(in: frontItem.toBlock, direction: frontItem.toDirection, stopAt: currentSegment.stopAt)
        log.verbose("Train \(train) will stop at \(stopSensor) in block \(frontItem.toBlock)")
        
        // Head for the stop sensor, ending the route there if this is the last segment. This comes before the
        // awaits below: a sensor pulse processed during them must see the stop it makes
        setPhase(.approachingStop(stopSensor, waitTime, endsRoute: currentSegmentIsLast))
        try await setTrainState(.stoppingForTimer(stopSensor, waitTime))
        try await setTrainSpeed(inBlock: frontItem.toBlock)
        
        // No more processing for now
    }
         
    // The sensor a train entering the block in the direction stops at: when stopping on entry the start
    // sensor (set by the rear); otherwise the station sensor if there is one, otherwise the end sensor
    private func stopSensor(in block: Block, direction: BlockDirection, stopAt: StopPosition) throws -> Sensor {
        if stopAt == .entered {
            guard let startSensor = layout.sensorForBlock(block, atBlockStart: true, inDirection: direction) else {
                throw TrainError.applicationError("No start sensor for block \(block), \(direction)")
            }
            return startSensor
        }
        if let stationSensor = layout.stationSensorForBlock(block) {
            return stationSensor
        }
        guard let endSensor = layout.sensorForBlock(block, atBlockStart: false, inDirection: direction) else {
            throw TrainError.applicationError("No end sensor for block \(block), \(direction)")
        }
        return endSensor
    }
    
    private func processNextFrontPathItem() async throws {
        guard !isRetired else { return }
        let isRouteStart = frontItem == nil
        let startPhase = phase

        // Move to the next path item
        guard let nextItem = try await nextFrontPathItem() else {
            setPhase(.runningToEnd)
            return      // No more
        }
        frontItem = nextItem
        rearItems.append(nextItem)
        
        // Check for change in direction: a new segment starting in the opposite direction to the
        // train's travel direction in its current block reverses the train, which reverses its
        // travel direction in every block it holds. Within a segment the next item always starts
        // in the train's direction (a loop closure is handled when the front crosses it).
        if try await trainController.trainDirection(train) != nextItem.fromDirection {
            try await trainController.setTrainDirection(train, direction: nextItem.fromDirection)
            await stateService.reverseTravelDirection(of: train)
            
            // Reversing into a block the train still holds (it was straddling it, e.g. at a .single sensor
            // that can't show the rear leaving): the train never vacated it, so hold it again and drop the
            // rear item that would vacate it when the rear next passes the sensor in the block being left
            let snapshot = await stateService.snapshot()
            if let state = snapshot.blockState(nextItem.toBlock), state.train == train {
                switch state {
                case .occupied, .vacating:
                    try await stateService.setStateForBlock(nextItem.toBlock, newState: .occupied(train, nextItem.toDirection))
                    if let index = rearItems.dropLast().lastIndex(where: { $0.fromBlock == nextItem.toBlock }) {
                        rearItems.remove(at: index)
                    }
                case .reserved, .vacant:
                    break
                }
            }
        }

        // Allocate resources to the next block
        if let blockingResource = try await reserveOrRun(nextItem) {
            // A stationary train that may already be at or past its end of block sensor would not see it to
            // stop at: at the route start, or stopped at the sensor that is the end of the block in the
            // direction it now leaves (after a reversal the end is the other end, which it will reach).
            // Stay stopped until the resource is freed
            var isPastEndSensor: Bool {
                if isRouteStart { return true }
                if case .stoppedAtSensor(let sensor) = startPhase {
                    return sensor.block == nextItem.fromBlock && sensor.location.isEnd(nextItem.fromDirection)
                }
                return false
            }
            if isPastEndSensor {
                try await stopForResource(blockingResource, item: nextItem)
                return
            }
            setPhase(.waitingForResource(blockingResource, nextItem, stopped: false))
            try await setTrainState(.stoppingForResource(blockingResource, nextItem))
        } else {
            // Set the points on this path without default values
            for setting in nextItem.pointSettings where setting.point.defaultPosition == nil {
                // Don't override default positions e.g. on virtual back/back points
                try await stateService.setDirectionForPoint(setting.point, newDirection: setting.direction)
            }
        }
        
        // Set the speed for the new block
        try await setTrainSpeed(inBlock: nextItem.fromBlock)
    }
    
    // Work out the next path item for the front of the train: the first item of the path from the
    // block the front is entering to the end of the segment, or at the end of a segment the first item
    // of the next segment. Nil at the end of the route.
    private func nextFrontPathItem() async throws -> PathItem? {
        var segmentIndex = frontSegmentIndex
        let fromBlock: Block
        let direction: BlockDirection
        if let frontItem, frontItem.toBlock != frontItemEndBlock {
            // Carry on along the segment
            fromBlock = frontItem.toBlock
            direction = frontItem.toDirection
        } else {
            if let frontItem {
                // End of the segment: move on to the next one, starting where this one ended
                guard segmentIndex + 1 < route.segments.count else { return nil }
                segmentIndex += 1
                fromBlock = frontItem.toBlock
            } else {
                guard let startBlock else { throw TrainError.noStartBlockForRoute(route.id) }
                fromBlock = startBlock
            }
            direction = route.segments[segmentIndex].direction
        }

        // Change the segment only after the path search, which awaits the track state
        let (item, endBlock) = try await pathItem(from: fromBlock, direction: direction, segmentIndex: segmentIndex)
        frontSegmentIndex = segmentIndex
        frontItemEndBlock = endBlock
        return item
    }

    // The first item of a path from the block in the given direction to the end of the segment that keeps
    // clear of other trains, and the block it ends in. The segment's toBlock if there is a clear path to it,
    // otherwise the first of its alternative end blocks with one (and from which the route can continue).
    // If there is none, the shortest path to toBlock (the train then waits for the resource).
    private func pathItem(from fromBlock: Block, direction: BlockDirection, segmentIndex: Int) async throws -> (item: PathItem, endBlock: Block) {
        let snapshot = await stateService.snapshot()
        let toBlock = route.segments[segmentIndex].toBlock
        let isBlocked = { (blockRoute: Layout.BlockRoute) in
            blockRoute.needsUnusablePoint || snapshot.isBlocked(blockRoute, for: self.train)
        }

        // usablePath() throws if there is no route, so the path has at least one item
        let shortestPath = try layout.usablePath(fromBlock: fromBlock, toBlock: toBlock, direction: direction)
        if let clearPath = try? layout.path(fromBlock: fromBlock, toBlock: toBlock, direction: direction, isBlocked: isBlocked) {
            if clearPath != shortestPath {
                log.info("\(rd): Avoiding other trains: path to \(toBlock) is \(clearPath.pathItems) instead of \(shortestPath.pathItems)")
            }
            log.verbose("\(rd): Path to \(toBlock) is \(clearPath.pathItems)")
            return (clearPath.pathItems[0], toBlock)
        }
        
        for alternative in layout.alternativeEndBlocks[toBlock] ?? [] {
            // The next segment must be able to start from the alternative, without coming back through the
            // block being left or the block it stands in for (the train would go round to where it started)
            if segmentIndex + 1 < route.segments.count {
                let nextSegment = route.segments[segmentIndex + 1]
                guard let continuation = try? layout.usablePath(fromBlock: alternative, toBlock: nextSegment.toBlock, direction: nextSegment.direction) else { continue }
                if continuation.pathItems.dropLast().contains(where: { $0.toBlock == fromBlock || $0.toBlock == toBlock }) {
                    log.verbose("\(rd): Not using \(alternative) for \(toBlock): next segment goes back through \(fromBlock) or \(toBlock)")
                    continue
                }
            }
            if let clearPath = try? layout.path(fromBlock: fromBlock, toBlock: alternative, direction: direction, isBlocked: isBlocked) {
                log.info("\(rd): No clear path to \(toBlock): going to \(alternative) instead, path \(clearPath.pathItems)")
                return (clearPath.pathItems[0], alternative)
            }
        }
        
        log.verbose("\(rd): No path to \(toBlock) clear of other trains, taking \(shortestPath.pathItems)")
        return (shortestPath.pathItems[0], toBlock)
    }
    
    // Retry the path item after a resource was freed: move on if it can now be reserved,
    // otherwise stop and keep waiting
    private func resumeWithPathItem(_ item: PathItem) async throws {
        if let blockingResource = try await reserveOrRun(item) {
            // Stop the train if it is moving (normally stopped) and wait for the resource to be freed
            try await stopForResource(blockingResource, item: item)
            return
        }
        
        // No blocking resource: update the state to reflect the new item
        try await stateService.setStateForBlock(item.fromBlock, newState : .occupied(train, item.fromDirection))
        try await setTrainSpeed(inBlock: item.fromBlock)
    }
    
    // Try to reserve the path item, returning the blocking resource if the reservation failed.
    // Otherwise set the speed for the path item, mark the train running and return nil
    private func reserveOrRun(_ item: PathItem) async throws -> TrackResource? {
        if let blockingResource = try await stateService.reservePathItem(item, forTrain: train) {
            return blockingResource
        }
        
        // No blocking resource - just carry on
        // Power the route. The train state comes first: while it is waiting for a resource its end signal is at stop
        setPhase(.running(item))
        try await setTrainState(.running(item))
        try await setTrainSpeed(inBlock: item.fromBlock)
        return nil
    }
    
    // The train has exited the toBlock on the rear path item
    private func processVacatedBlock(_ block: Block) async throws {
        // Already vacant (freed by another path, e.g. the end of the route): just move the rear on
        if try await stateService.blockIsVacant(block) {
            log.debug("\(rd): Block \(block) already vacant when the rear left it")
            rearItems.removeFirst()
            return
        }
        guard try await stateService.trainForBlock(block) == train else {
            throw TrainError.applicationError("Train \(train) is not valid for vacated block \(block)")
        }
        
        // Free the block and remove the direction lock
        try await stateService.setStateForBlock(block, newState: .vacant)
        try await stateService.releaseDirectionLock(block: block, train: train)
        
        // The rear moves on to the next path item
        rearItems.removeFirst()
    }
        
    // Return if valid or throw if not
    private func validStateForStart(route: Route) async throws {
        switch routeState {
        case .dormant, .ended:
            return          // Never run, or finished: the route starts where the train is
            
        case .starting, .active:          // Unexpected
            throw TrainError.invalidRoute("\(rd): \(route): Run route \(route.id) but already in running state")
        case .error:
            throw TrainError.invalidRoute("\(rd): \(route): Attempt to run route in error state")
        case .ending:
            throw TrainError.invalidRoute("\(rd): \(route): Attempt to run route in ending state")
        }
    }
}
