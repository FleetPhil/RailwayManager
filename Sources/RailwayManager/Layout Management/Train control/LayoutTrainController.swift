import Foundation

actor LayoutTrainController {
    private let dccSessionStore = DCCSessionStore()
    private(set) var trainStates: [ Train: TrainRuntimeState] = [:]
    // Each train's travel direction in the block the front of the train is in
    private(set) var trainDirections: [Train: BlockDirection] = [:]
    
    // Which way each loco points: the block direction it travels in when commanded DCC forward.
    // A train with no entry faces forward, the orientation all current layouts assume.
    private(set) var trainFacing: [Train: BlockDirection] = [:]
    
    private var isHalted = false      // Only stop commands are passed on once set
    private var stallWarnings: [Train: String] = [:]    // Trains whose route has a stall warning, and its text

    init() {
    }

    func activateSession(_ session: Int, forAddress address: Int) async {
        guard let train = await dccSessionStore.pendingTrain(forAddress: address) else {
            log.debug("DCC: Ignored session \(session) for address \(address): no train waiting for a session")
            return
        }
        await dccSessionStore.setActive(train, session: session)
        
        log.debug("DCC: Session active and train \(train) idle for address \(address)")
        
        // Keep the block the train was last known to be in (normally already idle in it)
        trainStates[train] = .idle(trainStates[train]?.lastKnownBlock)
    }
    
    // The address is held by another session (ERR 2 to our RLOC): take it over with GLOC. If that is
    // refused, the train has no session
    private func stealSession(for train: Train) async throws {
        log.info("DCC: Address \(train.address) is taken: sending GLOC to steal it for train \(train)")
        await dccSessionStore.setStealing(train)
        try await CBUSManager.shared.stealSession(address: train.address)
    }
    
    // A DCC error (ERR) from the command station. The bus is shared, so most of them are for other cabs:
    // only act on those for a train of ours waiting for a session, or for one of our sessions
    func handleDCCError(code: Int, data1: Int, data2: Int) async throws {
        // Codes 1, 2 (and 3 in reply to GLOC) give the loco address, with bits 6 and 7 of AddrH set for a long address
        let address = (data1 & 0x3F) << 8 | data2
        let pendingTrain = await dccSessionStore.pendingTrain(forAddress: address)
        
        switch code {
        case 1:         // Loco stack full
            guard let train = pendingTrain else { return }
            log.error("DCC: Loco stack full: no session for train \(train)")
            await dccSessionStore.setDormant(train)
            
        case 2:         // Loco address taken, or, in reply to GLOC, steal not allowed
            guard let train = pendingTrain else { return }
            if await dccSessionStore.state(for: train) == .stealing {
                log.error("DCC: Steal refused for train \(train): no session")
                await dccSessionStore.setDormant(train)
            } else {
                try await stealSession(for: train)
            }
            
        case 3:         // Session not present: on one of our sessions (session id first, second byte zero), or the reply to GLOC
            if data2 == 0, let train = await dccSessionStore.train(forSession: data1) {
                await cancelSession(of: train, session: data1, reason: "no session")
            } else if let train = pendingTrain {
                log.error("DCC: No session to steal for train \(train)")
                await dccSessionStore.setDormant(train)
            }
            
        case 8:         // Session cancelled: another cab is stealing it. An ERR 8 while waiting for our own PLOC is for
                        // the other cab's session, so matches no train of ours
            if let train = await dccSessionStore.train(forSession: data1) {
                await cancelSession(of: train, session: data1, reason: "cancelled, stolen by another cab")
            }
            
        default:
            log.warning("DCC: Ignored error \(code) (data \(data1), \(data2))")
        }
    }
    
    // The command station no longer holds the session: stop using it. The train's next command fails
    // with noDCCSession, which takes the layout to the error state
    private func cancelSession(of train: Train, session: Int, reason: String) async {
        log.error("DCC: Session \(session) for train \(train) \(reason)")
        await dccSessionStore.setDormant(train)
    }


    func requestSession(for train: Train) async throws {
        if await dccSessionStore.session(for: train) != nil {
            log.debug("DCC: Session already active for train \(train)")
            return
        }
        
        await dccSessionStore.setAwaiting(train)
        log.debug("DCC: Sending RLOC for train address \(train.address)")
        try await CBUSManager.shared.requestSession(forAddress: train.address)
    }

    func releaseSession(for train: Train) async throws {
        guard let session = await dccSessionStore.session(for: train) else {
            log.debug("DCC: No session to release for train \(train)")
            return
        }
        try await CBUSManager.shared.releaseSession(session)
        await dccSessionStore.setDormant(train)
    }
    
    private func activeDCCSession(_ train: Train) async throws -> Int {
        // Wait for an active DCC session, but not forever: a command (especially a stop)
        // must fail loudly rather than hang if the session never arrives
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var activeSession = await dccSessionStore.session(for: train)
        while activeSession == nil {
            // Refused or cancelled: no session is coming
            guard await dccSessionStore.state(for: train) != .dormant, ContinuousClock.now < deadline else {
                throw TrainError.noDCCSession(train.id)
            }
            try await Task.sleep(for: .milliseconds(200))
            activeSession = await dccSessionStore.session(for: train)
        }
        guard let session = activeSession else {
            throw TrainError.noDCCSession(train.id)
        }
        
        return session
    }
    
    func trainDirection(_ train: Train) throws -> BlockDirection {
        guard let state = trainDirections[train] else {
            throw TrainError.noTrainDirection(train.id)
        }
        return state
    }
    
    // Which way the loco points (defaults to forward)
    func facing(_ train: Train) -> BlockDirection {
        trainFacing[train] ?? .forward
    }
    
    func setTrainFacing(_ train: Train, facing: BlockDirection) {
        guard facing != self.facing(train) else { return }
        log.verbose("Train \(train) now faces \(facing)")
        trainFacing[train] = facing
    }
    
    // Set the facing so that the loco travels in `direction` when commanded `dccDirection`.
    // This is the only conversion from a DCCDirection to a facing (the inverse of dccDirection(_:)).
    func setTrainFacing(_ train: Train, dccDirection: DCCDirection, travelling direction: BlockDirection) {
        setTrainFacing(train, facing: dccDirection == .forward ? direction : direction.oppositeDirection)
    }
    
    // The front of the train has crossed a connection where block orientation flips (a loop closure).
    // The train keeps moving the same way, so its travel direction and facing both flip together,
    // leaving the DCC direction unchanged.
    func crossOrientationChange(_ train: Train) throws {
        let direction = try trainDirection(train)
        trainDirections[train] = direction.oppositeDirection
        trainFacing[train] = facing(train).oppositeDirection
        log.verbose("Train \(train) crossed an orientation change: direction \(direction.oppositeDirection), faces \(facing(train))")
    }
    
    // The DCC direction to command so the train travels in its current block direction.
    // This is the only place a BlockDirection is converted to a DCCDirection:
    // DCC forward if the train is travelling the way the loco faces, otherwise DCC reverse.
    func dccDirection(_ train: Train) throws -> DCCDirection {
        try trainDirection(train) == facing(train) ? .forward : .reverse
    }
    
    // Return which end of the train (front or rear) has set the sensor taking into account
    // the loco's DCC direction (the sensor magnets are fixed to the train, not the track)
    func trainSensorLocationForOrientation(train: Train, orientation: SensorEventOrientation) throws -> TrainSensor {
        let direction = try dccDirection(train)
        if orientation == train.trainFrontSensorOrientation {           // Front sensor
            if direction == .forward {
                return .front
            } else {
                return .rear
            }
        } else {                // Rear sensor
            if direction == .forward {
                return .rear
            } else {
                return .front
            }
        }
    }
    
    func setTrainDirection(_ train: Train, direction: BlockDirection) throws {
        if let currentDirection = trainDirections[train] {
            if direction == currentDirection { return }
        }
         
        // Either no current direction is set or it is different to the one being commanded
        log.verbose("Train \(train) direction is \(direction)")
        trainDirections[train] = direction
    }
    
    func trainState(_ train: Train) throws -> TrainRuntimeState {
        guard let state = trainStates[train] else {
            throw TrainError.applicationError("No runtime state for train \(train.id)")
        }
        return state
    }
    
    func setTrainState(_ train: Train, state: TrainRuntimeState) async throws {
        if state == trainStates[train] { return }
        
        log.info("Train \(train) state from \(trainStates[train], default: "none") to \(state)")
        
        trainStates[train] = state
        
        try await MQTTManager.shared.sendTrainState(train: train, state: state, warning: stallWarnings[train])
    }

    // Set or clear (nil) the train's stall warning, republishing its state with it
    func setStallWarning(_ train: Train, _ text: String?) async throws {
        guard stallWarnings[train] != text else { return }
        stallWarnings[train] = text
        guard let state = trainStates[train] else { return }
        try await MQTTManager.shared.sendTrainState(train: train, state: state, warning: text)
    }
    
    // Send a keep-alive to every active session, best effort: a failure for one
    // session must not prevent the others from being kept alive
    func sendKeepAlives() async {
        for session in await dccSessionStore.activeSessions() {
            do {
                try await CBUSManager.shared.sendKeepAlive(session: session)
            } catch {
                log.error("Keep-alive failed for session \(session): \(error)")
            }
        }
    }
    
    func setSpeedforTrain(_ train: Train,
                      speed: TrainSpeed,
                      delay: TimeInterval = 0) async throws {
        
        let direction = try dccDirection(train)
        log.verbose("Train \(train) speed is \(speed) \(direction)")

        let session = GlobalOptions.noCBUS || GlobalOptions.noDCC ? nil : try await activeDCCSession(train)
        
        // No await between this check and passing the command on
        guard speed == .stop || !isHalted else {
            log.warning("Train \(train) not set to \(speed): all trains are halted")
            return
        }
        guard let session else { return }
        try await train.setSpeed(speed, direction: direction, delay: delay, session: session)
    }
    
    public func setTrainFunction(train: Train, function: Int, on: Bool) async throws {
        if GlobalOptions.noCBUS || GlobalOptions.noDCC {
            log.verbose("Train \(train) function \(function) \(on ? "on" : "off")")
            return
        }
        
        let session = try await activeDCCSession(train)
        
        try await train.setFunction(function, on: on, session: session)
    }

    
    // Stop every train for good, for the layout error state, which can't be left: a route handler that
    // carries on after a wait must not move a train again
    func haltAllTrains() async {
        isHalted = true
        await stopAllTrains()
    }
    
    // Stop every active train, best effort: a failure for one train must not prevent
    // stopping the others. Falls back to a track-wide emergency stop on any failure.
    func stopAllTrains() async {
        var stopFailed = false
        let activeTrains = await dccSessionStore.activeTrains()
        for activeTrain in activeTrains {
            do {
                try await setSpeedforTrain(activeTrain, speed: .stop)
                try await setTrainState(activeTrain, state: .idle(trainStates[activeTrain]?.lastKnownBlock))
            } catch {
                stopFailed = true
                log.error("Failed to stop train \(activeTrain): \(error)")
            }
        }
        
        if stopFailed {
            do {
                log.warning("CBUS emergency stop")
                try await CBUSManager.shared.stopAllTrains()
            } catch {
                log.error("CBUS emergency stop failed: \(error)")
            }
        }
        
        
    }
}
