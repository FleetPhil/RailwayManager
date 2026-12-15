//
//  MQTTManager.swift
//  ModelRailway
//
//  Created by Phil Diggens on 29/03/2026.
//

import Foundation
import MQTTNIO
import NIOPosix
import NIOCore

actor MQTTManager: Sendable {
    static let shared: MQTTManager = MQTTManager()
    
    enum MQTTState {
        case idle
        case connected
        case error
    }
    
    enum LayoutItem: Int, Codable {
        case signal     = 1
        case block      = 2
        case point      = 3
        case train      = 4
    }

    struct LayoutItemState: Codable {
        var itemType: LayoutItem
        var itemID: String
        var itemState: String
        var additionalInformation: String?
        var currentBlock: String?       // Trains only: the block the train was last known to be in
    }
    
    // Payload for the result topic: the outcome of a route request, the route and train it concerns
    // and the error text (empty on success)
    struct RouteResult: Codable {
        var success: Bool
        var routeID: Int?
        var trainID: Int?
        var message: String
    }
    
    // Payload for the trains topic: one entry per train in the roster
    struct TrainInfo: Codable {
        var id: Int
        var name: String
        var address: Int        // DCC address
        var length: Int         // cm
    }

    // Payload for a train's departure topic: the route a routine will next run the train on, and when.
    // Published retained before each of the routine's routes; cleared (empty payload) when the routine ends
    struct TrainDeparture: Codable {
        var trainID: Int
        var routine: String
        var routeID: Int
        var departAt: Int       // Unix time, seconds
        var segments: [RouteParams.SegmentParams]
    }
    
    private var client: MQTTClient? = nil
    private var mqttState: MQTTState = .idle
    
    // The most recently queued state publish: each one waits for the one before, so they go out in order
    private var lastQueuedPublish: Task<Void, Never>? = nil
    
    private let topic = "railway"
    private let stateTopic = "/state"
    private let layoutTopic = "/topology"
    private let routeTopic = "/route"
    private let resultTopic = "/result"
    private let trainsTopic = "/trains"

    private init() {
        // Broker location is set from the command line options (or their env/default values)
        client = MQTTClient(
            host: GlobalOptions.mqttHost,
            port: GlobalOptions.mqttPort,
            identifier: "ModelRailway",
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton)
        )
    }
    
    func connect() async throws {
        if GlobalOptions.noMQTT {
            try client?.syncShutdownGracefully()
            client = nil
            return
        }
        
        switch mqttState {
        case .idle:
            // connect to MQTT
            try? await client?.shutdown()       // In case connection is open

            do {
                try await client?.connect()
                mqttState = .connected
            } catch {
                mqttState = .error
                throw TrainError.MQTTConnectFail(error.localizedDescription)
            }
            
        case .connected:
            break
        case .error:
            break
            
        }
    }
    
    // Send any queued publishes, then close the connection
    func disconnect() async throws {
        await flush()
        try client?.syncShutdownGracefully()
        client = nil
    }
    
    // Queue publishes to be sent in turn, without the caller waiting for the broker, as item states are
    // published from the middle of train control. A failure is logged, and reported with the event if given
    private func enqueue(_ payload: String, to topics: [(name: String, retain: Bool)], describing item: String,
                         failureEvent: LayoutEvent? = nil) {
        guard let client else { return }
        
        let previous = lastQueuedPublish
        lastQueuedPublish = Task {
            await previous?.value
            do {
                for topic in topics {
                    try await client.publish(to: topic.name,
                                             payload: ByteBufferAllocator().buffer(string: payload),
                                             qos: .atLeastOnce,
                                             retain: topic.retain)
                }
            } catch {
                log.error("MQTT publish failed for \(item): \(error)")
                if let failureEvent { await LayoutEventHub.shared.publish(failureEvent) }
            }
        }
    }
    
    // Wait for the publishes queued so far to be sent, giving up after the timeout so that an
    // unresponsive broker can't stop the program ending
    func flush(timeout: Duration = .seconds(5)) async {
        guard let pending = lastQueuedPublish else { return }
        
        let (results, continuation) = AsyncStream.makeStream(of: Bool.self)
        Task {
            await pending.value
            continuation.yield(true)
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.yield(false)
        }
        for await isSent in results {
            if !isSent { log.warning("Gave up waiting for queued MQTT publishes after \(timeout)") }
            break
        }
        timer.cancel()
    }
    
    // Collects topic names from a publish listener task
    private actor TopicCollector {
        private(set) var names: Set<String> = []
        func add(_ name: String) { names.insert(name) }
    }
    
    // Remove every retained block and train state left on the broker, e.g. by a previous run or another
    // layout. The broker can't list its retained topics, so subscribe to them (retained messages arrive
    // straight after the subscription), collect their names for a moment and then clear each one by
    // publishing an empty retained payload.
    func clearRetainedStates() async throws {
        guard GlobalOptions.noMQTT == false, let client else { return }
        
        let prefix = topic + stateTopic + "/"
        let filters = [prefix + "block/+", prefix + "train/+", prefix + "departure/+"]
        
        let collector = TopicCollector()
        let listener = client.createPublishListener()
        let task = Task {
            for await result in listener {
                if case .success(let publish) = result,
                   publish.retain,
                   publish.topicName.hasPrefix(prefix),
                   publish.payload.readableBytes > 0 {
                    await collector.add(publish.topicName)
                }
            }
        }
        
        _ = try await client.subscribe(to: filters.map { MQTTSubscribeInfo(topicFilter: $0, qos: .atLeastOnce) })
        try await Task.sleep(for: .milliseconds(750))
        task.cancel()
        try await client.unsubscribe(from: filters)
        
        let names = await collector.names
        for name in names {
            try await client.publish(to: name, payload: ByteBuffer(), qos: .atLeastOnce, retain: true)
        }
        log.info("Cleared \(names.count) retained states")
    }
    
    func sendTopolology(fromLayout: Layout) async throws {
        // A new topology means a new run: wipe the retained states of the previous one first
        do {
            try await clearRetainedStates()
        } catch {
            log.error("Failed to clear retained states: \(error)")
        }
        
        do {
            let payload = try String(decoding: JSONEncoder().encode(stateTopology(fromLayout)), as: UTF8.self)
            // Retained so that a state viewer connecting later still receives the topology
            try await client?.publish(to: topic + layoutTopic,
                                      payload: ByteBufferAllocator().buffer(string: payload),
                                      qos: .atLeastOnce,
                                      retain: true)
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("Failed to publish layout topology")
        }
    }
    
    // Publish the train roster, retained so that a viewer connecting later still receives it
    func sendTrains(_ roster: TrainRoster) async throws {
        do {
            let trains = roster.trains.map { TrainInfo(id: $0.id, name: $0.name, address: $0.address, length: $0.length) }
            let payload = try String(decoding: JSONEncoder().encode(trains), as: UTF8.self)
            try await client?.publish(to: topic + trainsTopic,
                                      payload: ByteBufferAllocator().buffer(string: payload),
                                      qos: .atLeastOnce,
                                      retain: true)
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("Failed to publish train roster")
        }
    }
    
    // Publish when a routine will next run the train and on which route, retained on state/departure/<id>
    func sendTrainDeparture(train: Train, routine: String, route: Route, departAt: Date) {
        let departure = TrainDeparture(
            trainID: train.id,
            routine: routine,
            routeID: route.id,
            departAt: Int(departAt.timeIntervalSince1970.rounded()),
            segments: route.segments.map {
                RouteParams.SegmentParams(toBlock: $0.toBlock.id, direction: $0.direction,
                                          waitTime: $0.waitTime, stopAt: $0.stopAt)
            })
        do {
            let payload = try String(decoding: JSONEncoder().encode(departure), as: UTF8.self)
            if GlobalOptions.noMQTT {
                log.debug("Payload: \(payload)")
            } else {
                enqueue(payload, to: [(departureTopic(trainID: train.id), true)], describing: "train \(train.id) departure")
            }
        } catch {
            handleJSONError(error)
        }
    }

    // Clear the train's retained departure: it has no routine running
    func clearTrainDeparture(train: Train) {
        guard GlobalOptions.noMQTT == false else { return }
        enqueue("", to: [(departureTopic(trainID: train.id), true)], describing: "train \(train.id) departure")
    }

    private func departureTopic(trainID: Int) -> String {
        topic + stateTopic + "/departure/\(trainID)"
    }

    // An item's state goes on the state topic and, retained, on its own subtopic (state/<kind>/<id>)
    // so a viewer that connects later can read the latest state of every item.
    // A retained message is kept per topic, so the shared state topic cannot be retained itself.
    private func stateTopics(retainedAs kind: String, id: String) -> [(name: String, retain: Bool)] {
        [(topic + stateTopic, false), (topic + stateTopic + "/" + kind + "/" + id, true)]
    }
    
    // The item state functions below only queue the publish: they must stay synchronous
    func sendSignalState(signal: Signal, state: SignalState) throws {
        do {
            let state = LayoutItemState(itemType: .signal,
                                        itemID: "\(signal.id)",
                                        itemState: state.description)
            let payload = try String(decoding: JSONEncoder().encode(state), as: UTF8.self)
            if GlobalOptions.noMQTT {
//                log.debug("Payload: \(payload)")
            } else {
                enqueue(payload, to: [(topic + stateTopic, false)], describing: "signal \(signal.id) state")
            }
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("MQTT publish failed for signal state")
        }
    }

    func sendPointState(point: Point, state: PointDirection, associatedBlock: String?) throws {
        do {
            let state = LayoutItemState(itemType: .point,
                                        itemID: "\(point.id)",
                                        itemState: state.rawValue + "/" + "\(associatedBlock ?? "-")")
            let payload = try String(decoding: JSONEncoder().encode(state), as: UTF8.self)
            
            if GlobalOptions.noMQTT {
//                log.debug("Payload: \(payload)")
            } else {
                enqueue(payload, to: [(topic + stateTopic, false)], describing: "point \(point.id) state")
            }
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("MQTT publish failed for point state")
        }
    }

    // The train's state, with any warning (e.g. a stall) as the additional information
    func sendTrainState(train: Train, state: TrainRuntimeState, warning: String? = nil) throws {
        do {
            let state = LayoutItemState(itemType: .train,
                                        itemID: "\(train.id)",
                                        itemState: state.description,
                                        additionalInformation: warning,
                                        currentBlock: state.lastKnownBlock?.id)
            let payload = try String(decoding: JSONEncoder().encode(state), as: UTF8.self)
            
            if GlobalOptions.noMQTT {
                log.debug("Payload: \(payload)")
            } else {
                enqueue(payload, to: stateTopics(retainedAs: "train", id: state.itemID), describing: "train \(train.id) state",
                        failureEvent: .didFailToPublishTrainState(train.id))
            }
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("MQTT publish failed for train state")
        }
    }

    func sendBlockRuntimeState(block: Block,
                               blockState: BlockRuntimeState,
                               directionLocks: [Train] = []
    ) throws {
        var itemState: String = ""
        var additionalInformation: String = ""
        
        switch blockState {
        case .vacant:
            itemState = "vacant"
        case .reserved(let train, _):
            itemState = "reserved"
            additionalInformation = "Train \(train)"
        case .occupied(let train, _):
            itemState = "occupied"
            additionalInformation = "Train \(train)"
        case .vacating(let train, _):
            itemState = "vacating"
            additionalInformation = "Train \(train)"
        }
        
        do {
            if directionLocks.isEmpty == false {
                let lockString: String = "Locks: ".appending(directionLocks.map({ "\($0.id)" } ).joined(separator: ","))
                if additionalInformation.isEmpty == false { additionalInformation.append(", ") }
                additionalInformation.append(lockString)
            }
            
            let state = LayoutItemState(itemType: .block,
                                        itemID: block.id,
                                        itemState: itemState,
                                        additionalInformation: additionalInformation.isEmpty ? nil : additionalInformation)
            
            let payload = try String(decoding: JSONEncoder().encode(state), as: UTF8.self)
            if GlobalOptions.noMQTT {
//                log.debug("Payload: \(payload)")
            } else {
                enqueue(payload, to: stateTopics(retainedAs: "block", id: state.itemID), describing: "block \(block.id) state")
            }
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("MQTT publish failed for block state")
        }
    }
    
    // Publish a successful route request result (empty message) on the result topic
    func sendRouteSuccess(routeID: Int? = nil, trainID: Int? = nil) async throws {
        try await sendRouteResult(RouteResult(success: true, routeID: routeID, trainID: trainID, message: ""))
    }
    
    // Publish a failed route request result with the error message on the result topic
    func sendRouteError(_ message: String, routeID: Int? = nil, trainID: Int? = nil) async throws {
        try await sendRouteResult(RouteResult(success: false, routeID: routeID, trainID: trainID, message: message))
    }
    
    private func sendRouteResult(_ result: RouteResult) async throws {
        do {
            let payload = try String(decoding: JSONEncoder().encode(result), as: UTF8.self)
            
            if GlobalOptions.noMQTT {
                log.debug("Payload: \(payload)")
            } else {
                try await client?.publish(to: topic + resultTopic,
                                          payload: ByteBufferAllocator().buffer(string: payload),
                                          qos: .atLeastOnce)
            }
        } catch {
            handleJSONError(error)
            throw TrainError.applicationError("MQTT publish failed for route result")
        }
    }
    
    // Subscribe to the route topic and return a stream of the route requests received on it
    // Invalid payloads are logged and skipped; returns nil if MQTT is disabled
    func routeRequests() async throws -> AsyncStream<RouteParams>? {
        guard GlobalOptions.noMQTT == false, let client else { return nil }
        
        let routeTopicName = topic + routeTopic
        _ = try await client.subscribe(to: [MQTTSubscribeInfo(topicFilter: routeTopicName, qos: .atLeastOnce)])
        
        let listener = client.createPublishListener()
        let (stream, continuation) = AsyncStream.makeStream(of: RouteParams.self)
        
        let task = Task {
            for await result in listener {
                switch result {
                case .success(let publish):
                    guard publish.topicName == routeTopicName else { continue }
                    
                    guard let payload = publish.payload.getString(at: publish.payload.readerIndex,
                                                                  length: publish.payload.readableBytes),
                          let data = payload.data(using: .utf8) else {
                        log.error("Ignored route request with unreadable payload")
                        continue
                    }
                    
                    do {
                        continuation.yield(try JSONDecoder().decode(RouteParams.self, from: data))
                    } catch {
                        log.error("Ignored invalid route request: \(error)")
                    }
                    
                case .failure(let error):
                    log.error("MQTT route listener error: \(error)")
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        
        return stream
    }
    
    private func handleJSONError(_ error: Error) {
        switch error {
        case EncodingError.invalidValue(let value, let context):
            log.error("JSON encoding error: invalid value \(value), path: \(context.codingPath), description: \(context.debugDescription)")
        default:
            log.error("MQTT publish error: \(error)")
        }
    }

}

extension MQTTManager {
    // Raw route data received over MQTT: the train to run and the Layout.path()
    // parameters for each segment of the route
    struct RouteParams: Codable, Sendable {
        struct SegmentParams: Codable, Sendable {
            var toBlock: String
            var direction: BlockDirection
            var waitTime: WaitTime?         // No stop at segment end if nil
            var stopAt: StopPosition?       // Stop at the end of the block if nil

            // The segment on the layout; throws if the block is not in it
            func segment(in layout: Layout, routeID: Int) throws -> Segment {
                guard layout.hasBlock(toBlock) else {
                    throw TrainError.invalidPath("Unknown block \(toBlock) in route \(routeID)")
                }
                return Segment(toBlock: layout.block(toBlock),
                               direction: direction,
                               waitTime: waitTime,
                               stopAt: stopAt ?? .end)
            }
        }
        
        // MARK: Commands for the railway manager
        enum RouteCommand: Int, Codable, Sendable {
            case runRoute       = 1
            case stopAllTrains  = 2
            case endManager     = 3
        }

        var command: RouteCommand
        var routeID: Int
        var trainID: Int
        var startBlock: String?                     // The block the train must be in; where it is if nil
        var initialDCCDirection: DCCDirection?     // Keep the train's current facing if nil
        var segments: [SegmentParams]
    }
    
    // What a block end or a point leg joins: a block, or a leg of a point
    struct ConnectionTopology: Codable {
        var block: String?              // The block, if joined to a block
        var point: Int?                 // The point, if joined to a point
        var leg: PointDirection?        // The leg of that point

        init?(exit: BlockExit?) {
            switch exit {
            case .block(let block):
                self.block = block.id
            case .point(let setting):
                point = setting.point.id
                leg = setting.direction
            case .noExit, .unknown, nil:
                return nil
            }
        }

        init?(connection: PointConnection?) {
            switch connection {
            case .block(let block):
                self.block = block.id
            case .point(let point, let leg):
                self.point = point.id
                self.leg = leg
            case nil:
                return nil
            }
        }
    }

    struct BlockTopology: Codable {
        var forwardEndSignal: Int?   // Signal at block end in the forward direction
        var reverseEndSignal: Int?   // Signal at block end in the reverse direction
        var length: Int?             // cm, omitted if not known
        var forwardExit: ConnectionTopology?    // Omitted if the track ends here
        var reverseExit: ConnectionTopology?    // Omitted if the track ends here
    }

    struct PointTopology: Codable {
        var branchOrientation: BranchOrientation
        var defaultPosition: PointDirection?
        var single: ConnectionTopology?
        var straight: ConnectionTopology?
        var branch: ConnectionTopology?
    }

    struct StationTopology: Codable {
        var platforms: [String : String]   // Platform number -> block id (the number as a string, so it encodes as a JSON object)
    }

    struct StateTopology: Codable {
        var layoutName: String
        var stationTopologies: [String : StationTopology]   // Keyed by station name
        var blockTopologies: [String : BlockTopology]
        var signalLocations: [ Int : String ]
        var points: [ Int ]
        var pointTopologies: [ Int : PointTopology ]
    }

    func stateTopology(_ from: Layout) -> StateTopology {
        let blockTopologies: [ String : BlockTopology ] = from.blocks.reduce(into: [:], { result, next in
            let fs = from.signals.first(where: { $0.location == next && $0.direction == .forward })
            let rs = from.signals.first(where: { $0.location == next && $0.direction == .reverse })

            result[next.id] = BlockTopology(forwardEndSignal: fs?.id,
                                            reverseEndSignal: rs?.id,
                                            length: next.length,
                                            forwardExit: ConnectionTopology(exit: next.blockExit[.forward]),
                                            reverseExit: ConnectionTopology(exit: next.blockExit[.reverse]))
        })
        
        let signalLocations: [ Int :  String ] = from.signals.reduce(into: [:], { result, next in
            result[next.id] = next.location.id
        })

        let pointTopologies: [ Int : PointTopology ] = from.points.reduce(into: [:], { result, next in
            result[next.id] = PointTopology(branchOrientation: next.branchOrientation,
                                            defaultPosition: next.defaultPosition,
                                            single: ConnectionTopology(connection: next.connections[.single]),
                                            straight: ConnectionTopology(connection: next.connections[.splitStraight]),
                                            branch: ConnectionTopology(connection: next.connections[.splitBranch]))
        })

        let stationTopologies: [ String : StationTopology ] = from.stations.reduce(into: [:], { result, next in
            result[next.name] = StationTopology(platforms: Dictionary(uniqueKeysWithValues: next.platforms.map({ (String($0.number), $0.block.id) })))
        })

        return StateTopology(layoutName: from.name,
                             stationTopologies: stationTopologies,
                             blockTopologies: blockTopologies,
                             signalLocations: signalLocations,
                             points: from.points.map(\.id),
                             pointTopologies: pointTopologies
        )
    }
}

