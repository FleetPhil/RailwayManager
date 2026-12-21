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
    case warning            // Active or ending, but the train has stalled: commanded to move, no new block for a while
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

        // The route is under way: past its start sequence and not yet ended
        var isRunningRoute: Bool {
            switch self {
            case .dormant, .starting, .ended, .error:   false
            default:                                    true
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
        didSet { logRouteStateChange() }
    }

    // Change the phase, unless the operator has been retired
    private func setPhase(_ newPhase: Phase) {
        guard !isRetired else { return }
        phase = newPhase
    }

    // Operator State: the phase's, or a warning while the train is stalled
    var routeState: RouteState {
        let state = phase.routeState
        if isStalled && (state == .active || state == .ending) { return .warning }
        return state
    }

    // The route state last logged, so each change is logged once, whether from the phase or a stall
    private var loggedRouteState: RouteState = .dormant

    private func logRouteStateChange() {
        guard routeState != loggedRouteState else { return }
        loggedRouteState = routeState
        log.info("\(rd): Route state now \(routeState)")
    }

    // Stall warning: the train has been commanded to move but has not entered a new block within this time
    static let stallWarningTime: Duration = .seconds(60)

    // The watch for a stall: started when the train is commanded to move and restarted as it enters each block,
    // cancelled when it stops. When it runs out it publishes .didDetectStall, which the layout manager passes
    // back to handleStallTimeout
    private var stallWatch: (id: UUID, task: Task<Void, Never>)? = nil

    // The train is stalled: the route is in the warning state until the train enters a new block
    private var isStalled = false {
        didSet { logRouteStateChange() }
    }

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
    
    // Abandon the route for good (stop all): any timer is cancelled and later events are ignored, as the
    // train may since have been stopped, moved or given a route by a new operator
    func retire() async {
        isRetired = true
        timer?.task?.cancel()
        timer = nil
        phase = .dormant
        await clearStall()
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
        
        await clearStall()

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
                        delay = 1
                    case (.left, _), (.right, _):
                        newSpeed = .normal      // Transitioning over points
                        delay = 2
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
            log.info("Train \(train.id) speed is \(newSpeed) \(trainDirection) (was \(lastCommandedTrainSpeed))")
            if lastCommandedTrainSpeed == .stop {
                startStallWatch()       // Moving off: the time in the block counts from now
            }
            lastCommandedTrainSpeed = newSpeed
            
            try await trainController.setSpeedforTrain(train, speed: lastCommandedTrainSpeed, delay: delay)
        }
    }
    
    // Stop the train immediately. The caller has already set a phase in which the train is stopped
    private func stopTrain() async throws {
        log.info("Train \(train) stopped (was \(lastCommandedTrainSpeed))")

        // Record the stop so the next speed calculation always sends a fresh command
        lastCommandedTrainSpeed = .stop
        cancelStallWatch()          // Stopped: the time in the block no longer counts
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
    
    // MARK: - Timers
    
    // Work that takes time: done in its own task so it does not hold up event processing
    private enum TimedWork: Equatable {
        case delay(Duration)
        case startFunctions                                 // The train's start functions (e.g. sounds)
        case routeEndSteps(wait: Duration?)                 // Any segment wait, the stop functions, then a short pause
    }
    
    // The timer the operator has running, if any. When its work is done it publishes .didEndTimer, which
    // the layout manager passes back to handleTimerEnded, so the event it then posts, and any error, are
    // processed like any other layout event. A stop all cancels it
    private struct RouteTimer {
        let id: UUID
        let work: TimedWork
        let event: RouteEvent                               // Posted when the work is done
        var task: Task<Void, Never>? = nil
        var failure: (any Error)? = nil
    }
    private var timer: RouteTimer? = nil
    
    // Start the work, posting the event once it is done
    private func startTimer(_ work: TimedWork, then event: RouteEvent) {
        if let timer {
            log.warning("\(rd): Starting timer for \(work) while \(timer.work) is running: cancelling it")
            timer.task?.cancel()
        }
        let id = UUID()
        timer = RouteTimer(id: id, work: work, event: event)
        timer?.task = Task {
            var failure: (any Error)? = nil
            do {
                try await self.run(work)
            } catch is CancellationError {
                return              // Cancelled by a stop all: nothing more to do
            } catch {
                failure = error
            }
            await self.timerDone(id, failure: failure)
        }
    }
    
    private func run(_ work: TimedWork) async throws {
        switch work {
        case .delay(let duration):
            try await Task.sleep(for: duration)
            
        case .startFunctions:
            // In order, waiting for each function's delay before the next
            for startFunction in train.startFunctions {
                log.verbose("\(rd): Start function \(startFunction.function) for train \(train.id)")
                try await runFunction(startFunction.function, delay: startFunction.delay, latching: startFunction.latching)
            }
            
        case .routeEndSteps(let wait):
            if let wait {
                try await Task.sleep(for: wait)
            }
            // The train's stop functions (e.g. sounds, light off) in order, waiting for each function's delay
            for stopFunction in train.stopFunctions {
                log.verbose("\(rd): Stop function \(stopFunction.function) for train \(train.id)")
                try await runFunction(stopFunction.function, delay: stopFunction.delay, latching: stopFunction.latching)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    
    // The timer's work is done: hand it to the layout manager's event processing
    private func timerDone(_ id: UUID, failure: (any Error)?) async {
        guard !isRetired, timer?.id == id else { return }
        timer?.task = nil
        timer?.failure = failure
        await LayoutEventHub.shared.publish(.didEndTimer(train, id))
    }
    
    // A timer has ended (from the layout manager): post its event, or throw the error its work failed with.
    // A route that fails to start (its start functions or first path item) goes to the error state, which
    // the route request reports
    func handleTimerEnded(_ id: UUID) async throws {
        guard !isRetired, let endedTimer = timer, endedTimer.id == id else { return }   // Cancelled or superseded
        timer = nil
        do {
            if let failure = endedTimer.failure { throw failure }
            try await dispatch(endedTimer.event)
        } catch {
            guard endedTimer.work == .startFunctions else { throw error }
            log.error("\(rd): Route start failed: \(error)")
            setPhase(.error(error as? TrainError ?? .applicationError("Route start failed: \(error)")))
        }
    }
    
    // MARK: - Stall warning

    // Start the stall watch afresh: the train is moving off, or has entered a new block
    private func startStallWatch() {
        cancelStallWatch()
        let id = UUID()
        let task = Task {
            do {
                try await Task.sleep(for: Self.stallWarningTime)
            } catch {
                return              // Cancelled: the train stopped or moved on
            }
            await self.stallWatchDone(id)
        }
        stallWatch = (id, task)
    }

    private func cancelStallWatch() {
        stallWatch?.task.cancel()
        stallWatch = nil
    }

    private func stallWatchDone(_ id: UUID) async {
        guard !isRetired, stallWatch?.id == id else { return }
        await LayoutEventHub.shared.publish(.didDetectStall(train, id))
    }

    // The stall watch has run out (from the layout manager): the train is still commanded to move but has not
    // entered a new block. Warn, leaving the train commanded to move, so it carries on once it gets going again
    func handleStallTimeout(_ id: UUID) async throws {
        guard !isRetired, let watch = stallWatch, watch.id == id else { return }   // Cancelled or restarted
        stallWatch = nil
        guard phase.isTrainMoving, !isStalled else { return }
        isStalled = true
        let block = try? await trainController.trainState(train).lastKnownBlock
        let seconds = Int(Self.stallWarningTime.components.seconds)
        let text = "Stalled: no new block for \(seconds) s" + (block.map { " (in block \($0))" } ?? "")
        log.warning("\(rd): Train \(train) has not entered a new block for \(seconds) s"
                    + (block.map { " (in block \($0))" } ?? "") + ": stall warning")
        try await trainController.setStallWarning(train, text)
    }

    // Stop watching for a stall and clear any warning
    private func clearStall() async {
        cancelStallWatch()
        guard isStalled else { return }
        isStalled = false
        try? await trainController.setStallWarning(train, nil)
    }

    // The front has entered a new block: the train is moving, so clear any warning and time the new block
    private func enteredNewBlock() async throws {
        await clearStall()
        if phase.isTrainMoving {
            startStallWatch()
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
        log.info("Sensor \(sensor) \(orientation) set at \(startEndText) of block \(sensor.block) for train \(train) (\(trainSensor)) ")
        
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
        guard !rearItems.isEmpty else { return }     // Rear has cleared every item so far
        if isStartOfBlock, let index = rearItems.firstIndex(where: { $0.toBlock == sensor.block }) {
            // The rear can only reach a later item by passing the start of each earlier item's toBlock, so
            // those sensors were missed: clear their items too, or the rear would never catch up
            for missedItem in rearItems[..<index] {
                let missedSensor = layout.sensorForBlock(missedItem.toBlock, atBlockStart: true, inDirection: missedItem.toDirection)
                log.warning("\(rd): Rear sensor \(missedSensor.map { "\($0)" } ?? "at the start of block \(missedItem.toBlock)") missed for train \(train): clearing block \(missedItem.fromBlock) on sensor \(sensor)")
                try await dispatch(.rearEnteredToBlock(sensor, missedItem))
            }
            // There could be more than 1 vacating block, only vacate the one where the sensor is
            try await dispatch(.rearEnteredToBlock(sensor, rearItems[0]))
        }

        // The rear passing the start of the end block: the train is wholly in it
        if isStartOfBlock && isStoppingOnEntry && sensor.block == frontItemEndBlock {
            try await dispatch(.rearEnteredEndBlock(sensor))
        }
    }

    // MARK: - Route events

    // Something that has happened to the route: from a sensor, the layout or the operator's own steps
    private enum RouteEvent: Equatable {
        case start                                          // Run the route: start sequence, then move off
        case startSequenceDone                              // Start functions finished
        case frontEnteredToBlock(Sensor)                    // Front at the start of the front item's toBlock
        case arrivedToStop(PathItem, WaitTime)              // Block states set for the block the front stops in
        case frontInToBlock(Sensor, isEndOfBlock: Bool)     // Front at a sensor in the toBlock that is not only a start sensor
        case frontAtFromBlockEnd(Sensor, PathItem)          // Front at the end of the front item's fromBlock
        case rearEnteredToBlock(Sensor, PathItem)           // Rear at the start of the rear item's toBlock: its fromBlock is clear
        case rearEnteredEndBlock(Sensor)                    // Rear at the start of the end block, stopping on entry: train wholly in it
        case stopDelayDone(Sensor)                          // Run on past the sensor the stop was made at by its stop delay
        case segmentWaitDone                                // Stopped at a segment end for its wait time
        case routeEndStepsDone                              // Stopped at the route end, blocks freed, waited, stop functions run
        case routeFinished                                  // Session released
        case resourceFreed(TrackResource)                   // A track resource another train held is free
    }

    // A step the operator takes. The steps a transition returns are taken in turn; anything that takes time
    // is done by a timer, which posts an event when it is done
    private enum RouteAction {
        case occupyStartBlock(Block)                        // Start block occupied in the route's initial direction
        case setInitialDirectionAndStop                     // Train set to the route's initial direction and stopped
        case occupyToBlock(PathItem)                        // fromBlock vacating, toBlock occupied, crossing any loop closure
        case markVacating(Block, BlockDirection)
        case vacate(Block)                                  // Rear has left the block: free it and its direction lock
        case advanceFront                                   // Reserve the next path item: ends running, waiting for a resource
                                                            // or running to the route end
        case retryWaitingItem(PathItem, isAwaited: Bool)    // Work the waiting item out again, resume if it can be reserved
        case setSpeed(Block)
        case stopTrain
        case enteredNewBlock                                // Front in a new block: clear any stall, time the new block
        case publishTrainState(TrainRuntimeState)
        case freeBlocks(except: Block)                      // Free every other block the train holds
        case startTimer(TimedWork, then: RouteEvent)        // Do the work in its own task, then post the event
        case releaseSession
        case publishRouteEnded
        case post(RouteEvent)                               // Process a further event
    }

    // Process a route event: move to the phase the table gives and take its actions
    private func dispatch(_ event: RouteEvent) async throws {
        for action in try transition(event) {
            try await perform(action)
        }
    }

    // MARK: - State / event table

    // The phase an event moves the operator to and the actions it takes there. It never awaits, so the
    // new phase is in place before any action runs: an event processed while an action waits (a repeated
    // sensor pulse, say) sees it. An event not handled in the current phase is ignored
    private func transition(_ event: RouteEvent) throws -> [RouteAction] {
        switch event {
        case .start:
            guard phase.routeState.isInactive else { return [] }
            guard let startBlock else { throw TrainError.noStartBlockForRoute(route.id) }
            setPhase(.starting)
            return [.occupyStartBlock(startBlock), .setInitialDirectionAndStop,
                    .startTimer(.startFunctions, then: .startSequenceDone)]

        case .startSequenceDone:
            guard phase == .starting else { return [] }
            // The train is stationary and only moves off once the first path item is reserved
            setPhase(.departing)
            return [.advanceFront]

        case .frontEnteredToBlock:
            guard let frontItem, phase.isRunningRoute else { return [] }
            // The train stops in the block if it is the end of the segment and the segment has a wait time
            guard frontItem.toBlock == frontItemEndBlock, let waitTime = currentSegment.waitTime else {
                return [.enteredNewBlock, .occupyToBlock(frontItem), .advanceFront]
            }
            guard !phase.hasArrivedToStop else {
                log.verbose("\(rd): Already arrived in block \(frontItem.toBlock), ignoring repeated sensor")
                return []
            }
            setPhase(.arriving)
            return [.enteredNewBlock, .occupyToBlock(frontItem), .post(.arrivedToStop(frontItem, waitTime))]

        case .arrivedToStop(let item, let waitTime):
            guard phase == .arriving else { return [] }
            let stopSensor = try self.stopSensor(in: item.toBlock, direction: item.toDirection, stopAt: currentSegment.stopAt)
            log.verbose("Train \(train) will stop at \(stopSensor) in block \(item.toBlock)")
            // Head for the stop sensor, ending the route there if this is the last segment
            setPhase(.approachingStop(stopSensor, waitTime, endsRoute: currentSegmentIsLast))
            return [.publishTrainState(.stoppingForTimer(stopSensor, waitTime)), .setSpeed(item.toBlock)]

        case .frontInToBlock(let sensor, let isEndOfBlock):
            return stopTransition(at: sensor, byRear: false, isEndOfBlock: isEndOfBlock)

        case .rearEnteredEndBlock(let sensor):
            return stopTransition(at: sensor, byRear: true, isEndOfBlock: false)

        case .stopDelayDone(let sensor):
            guard case .stopping(_, let endsRoute) = phase else { return [] }
            if endsRoute {
                // Stop, go idle in the block and free the train's other blocks, then wait, run the stop
                // functions and release the session
                setPhase(.finishing)
                let stopBlock = sensor.location.block
                let wait = currentSegment.waitTime.map { Duration.seconds($0.timeInterval) }
                return [.stopTrain, .publishTrainState(.idle(stopBlock)), .freeBlocks(except: stopBlock),
                        .startTimer(.routeEndSteps(wait: wait), then: .routeEndStepsDone)]
            }
            // Stop for the segment's wait time, then move on
            setPhase(.stoppedAtSensor(sensor))
            var actions: [RouteAction] = [.stopTrain, .publishTrainState(.stoppedAtSensor(sensor))]
            if let waitTime = currentSegment.waitTime {
                actions.append(.startTimer(.delay(.seconds(waitTime.timeInterval)), then: .segmentWaitDone))
            } else {
                actions.append(.post(.segmentWaitDone))
            }
            return actions
            
        case .segmentWaitDone:
            guard case .stoppedAtSensor = phase else { return [] }
            log.verbose("Timer ends for \(train)")
            return [.advanceFront]      // Starting with a request for the next track resource
            
        case .routeEndStepsDone:
            guard phase == .finishing else { return [] }
            return [.releaseSession, .post(.routeFinished)]
            
        case .routeFinished:
            guard phase == .finishing else { return [] }
            setPhase(.ended)
            return [.publishRouteEnded]

        case .frontAtFromBlockEnd(let sensor, let item):
            // The front item has not moved on: a train stopping for a resource stops here and waits
            switch phase {
            case .waitingForResource(let resource, _, stopped: false):
                setPhase(.waitingForResource(resource, item, stopped: true))
                return [.stopTrain, .publishTrainState(.stoppedForResource(resource, item))]
            case .waitingForResource(_, _, stopped: true):
                // A repeated pulse: the train is stopped at the end of the block, still holding it
                log.verbose("\(rd): Stopped for a resource, ignoring sensor \(sensor)")
                return []
            default:
                return [.markVacating(sensor.block, item.fromDirection)]
            }

        case .rearEnteredToBlock(_, let item):
            return [.vacate(item.fromBlock)]

        case .resourceFreed(let resource):
            // Resume if it is the resource awaited, or if waiting to enter the segment's end block and the
            // freed block is one the segment can end in
            guard case .waitingForResource(let awaitedResource, _, _) = phase, let waitingItem = frontItem else { return [] }
            let isAwaited = awaitedResource == resource
            var isFreedEndBlock: Bool {
                guard case .block(let block) = resource, waitingItem.toBlock == frontItemEndBlock else { return false }
                return layout.endBlocks(for: currentSegment.toBlock).contains(block)
            }
            guard isAwaited || isFreedEndBlock else { return [] }
            log.verbose("\(rd): Have \(isAwaited ? "expected" : "end block") resource \(resource)")
            return [.retryWaitingItem(waitingItem, isAwaited: isAwaited)]
        }
    }

    // A sensor that may stop the train at a segment end: the front at a sensor in the toBlock, or the rear
    // entering the end block when stopping on entry. A sensor can pulse more than once as a train passes it:
    // the stop is claimed by moving to .stopping, so it is made only once. isEndOfBlock is only used for the front
    private func stopTransition(at sensor: Sensor, byRear: Bool, isEndOfBlock: Bool) -> [RouteAction] {
        // A segment that stops once the train is wholly in its end block stops when the rear passes the
        // start sensor. The front reaching the end of the block first means the train is longer than the
        // block: stop there instead. Any other front sensor is ignored
        var isLongTrainStop = false
        if isStoppingOnEntry && !byRear {
            // A .single sensor is also the start sensor: wait for the rear to pass it
            guard isEndOfBlock, !sensor.location.isSingle else { return [] }
            log.warning("\(rd): Train \(train) reached the end of block \(sensor.block) before it was wholly in it: stopping")
            isLongTrainStop = true
        }

        switch phase {
        case .approachingStop(_, _, endsRoute: true), .runningToEnd:
            // The last block of the route: any sensor in it ends the route
            setPhase(.stopping(sensor, endsRoute: true))
            return runOn(past: sensor, stoppingAt: sensor)

        case .stopping(_, endsRoute: true), .finishing:
            log.verbose("\(rd): Already stopping, ignoring sensor \(sensor)")
            return []

        case .approachingStop(let stopSensor, _, endsRoute: false) where sensor == stopSensor || isLongTrainStop:
            // Stop at this sensor for the segment's wait time
            setPhase(.stopping(stopSensor, endsRoute: false))
            return runOn(past: stopSensor, stoppingAt: sensor)

        case .stopping(let stopSensor, endsRoute: false) where sensor == stopSensor || isLongTrainStop:
            log.verbose("\(rd): Already stopping, ignoring sensor \(sensor)")
            return []

        default:
            return []
        }
    }
    
    // Let the train run on past the stop sensor by its stop delay, then stop it (.stopDelayDone) at the sensor
    // the stop was made at
    private func runOn(past stopSensor: Sensor, stoppingAt sensor: Sensor) -> [RouteAction] {
        let delay = stopDelay(sensor: stopSensor)
        guard delay > 0 else { return [.post(.stopDelayDone(sensor))] }
        return [.startTimer(.delay(.seconds(delay)), then: .stopDelayDone(sensor))]
    }

    // MARK: - Actions

    // Take an action
    private func perform(_ action: RouteAction) async throws {
        switch action {
        case .occupyStartBlock(let block):
            try await stateService.setStateForBlock(block, newState: .occupied(train, route.initialDirection))

        case .setInitialDirectionAndStop:
            try await trainController.setTrainDirection(train, direction: route.initialDirection)
            try await trainController.setSpeedforTrain(train, speed: .stop)

        case .occupyToBlock(let item):
            try await stateService.setStateForBlock(item.fromBlock, newState: .vacating(train, item.fromDirection))
            try await stateService.setStateForBlock(item.toBlock, newState: .occupied(train, item.toDirection))
            // Crossing a loop closure flips the block orientation: the train's travel direction and facing
            // both change, so the DCC direction (and front/rear sensor detection) stays the same
            if item.fromDirection != item.toDirection {
                try await trainController.crossOrientationChange(train)
            }

        case .markVacating(let block, let direction):
            try await stateService.setStateForBlock(block, newState: .vacating(train, direction))

        case .vacate(let block):
            try await processVacatedBlock(block)

        case .advanceFront:
            try await processNextFrontPathItem()

        case .retryWaitingItem(let item, let isAwaited):
            try await retryWaitingItem(item, isAwaited: isAwaited)

        case .setSpeed(let block):
            try await setTrainSpeed(inBlock: block)

        case .stopTrain:
            try await stopTrain()

        case .enteredNewBlock:
            try await enteredNewBlock()

        case .publishTrainState(let state):
            try await setTrainState(state)

        case .freeBlocks(let stopBlock):
            // Setting the block state will trigger an event to free associated points
            for block in layout.blocks.filter({ $0 != stopBlock }) {
                if try await stateService.trainForBlock(block) == train {
                    try await stateService.setStateForBlock(block, newState: .vacant)
                }
            }
            // Every block but the stop block is now free, so no rear item has a block left to vacate: a later
            // rear sensor event (a short train, or a .single sensor tripped by both ends) must not free them again
            rearItems.removeAll()

        case .startTimer(let work, let event):
            startTimer(work, then: event)

        case .releaseSession:
            try await trainController.releaseSession(for: train)

        case .publishRouteEnded:
            await clearStall()
            await LayoutEventHub.shared.publish(.didEndRoute(train))

        case .post(let event):
            try await dispatch(event)
        }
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
    
    // A track resource has been freed: the operator may be waiting for it
    func handleFreedResource(_ trackResource: TrackResource) async throws {
        guard !isRetired else { return }
        try await dispatch(.resourceFreed(trackResource))
    }

    // Work the item waiting for a resource out again, as a path round other trains, or to another end block,
    // may now be clear, and resume with it if it can be reserved. Nothing was reserved for the waiting item,
    // so it can simply be replaced
    private func retryWaitingItem(_ waitingItem: PathItem, isAwaited: Bool) async throws {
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
    }

    // MARK: - Path item processing
    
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
        if await stateService.blockIsVacant(block) {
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
            
        case .starting, .active, .warning:          // Unexpected
            throw TrainError.invalidRoute("\(rd): \(route): Run route \(route.id) but already in running state")
        case .error:
            throw TrainError.invalidRoute("\(rd): \(route): Attempt to run route in error state")
        case .ending:
            throw TrainError.invalidRoute("\(rd): \(route): Attempt to run route in ending state")
        }
    }
}
