//
//  File.swift
//  
//
//  Created by Phil Diggens on 19/10/2024.
//

import Foundation

actor LayoutEventHub {
    static let shared = LayoutEventHub()

    private let bus = EventBus<LayoutEvent>()

    func publish(_ event: LayoutEvent) async {
        await bus.publish(event)
    }

    func subscribe() async -> AsyncStream<LayoutEvent> {
        await bus.subscribe()
    }
}

enum LayoutEventType {
    case layout
    case route
}

enum SensorEventOrientation: String, Codable, CustomStringConvertible {
    case north
    case south
    
    var description: String {
        return self == .north ? "N" : "S"
    }
    
    var trainSensor: TrainSensor {
        self == .north ? .front : .rear
    }
}

enum LayoutEvent: CustomStringConvertible, Equatable, Sendable {
    
    // Layout events
    case didOccupyBlock(Block, Train)        
    case didPushButton(Int)
    
    // Route events
    case didStartRoute(Train)
    case didEndTimer(Train, UUID)          // A route operator's timer has ended: train, timer id
    case didDetectStall(Train, UUID)       // A route operator's stall watch has run out: train, watch id
    
    // Shared events
    case didFreeResource(TrackResource)
    case didSetSensor(Int, SensorEventOrientation)
    case didUnsetSensor(Int, SensorEventOrientation)
    case didEndRoute(Train)
    
    // DCC Management
    case didGetSession(session: Int, address: Int)
    case didReceiveDCCError(code: Int, data1: Int, data2: Int)     // ERR from the command station
    
    // Layout Commands
    case stopAllTrainsResetTrack
    
    // Telemetry
    case didFailToPublishTrainState(Int)       // Train id
    
    nonisolated var description: String {
        switch self {
        case .didSetSensor(let sensor, let orientation):
            return "sensor \(sensor) set \(orientation)"
        case .didUnsetSensor(let sensor, let orientation):
            return "sensor \(sensor) unset \(orientation)"
        case .didPushButton(let button):
            return "button \(button)"
            
        case .didOccupyBlock(let block, let route):
            return "block \(block) occupied by route \(route)"
        case .didFreeResource(let resource):
            return "did free resource \(resource)"
        case .didEndTimer(let train, let timer):
            return "timer \(timer) ended for train \(train)"
        case .didDetectStall(let train, _):
            return "stall detected for train \(train)"
        case .didStartRoute(let route):
            return "did start route \(route)"
        case .didEndRoute(let route):
            return "did end routine \(route)"
            
        case .didGetSession(let session, let address):
            return "did get session \(session) for address \(address)"
        case .didReceiveDCCError(let code, let data1, let data2):
            return "DCC error \(code) (data \(data1), \(data2))"
            
        case .stopAllTrainsResetTrack:
            return "Stop all trains & reset track state"
        case .didFailToPublishTrainState(let train):
            return "failed to publish state of train \(train)"
        }
    }
    
    // True if event is relevant to route operators
    var isRouteEvent: Bool {
        switch self {
        case .didStartRoute:              true
        case .didEndRoute:                true

        case .didEndTimer:                  true
        case .didDetectStall:               true
        case .didFreeResource:              true
        case .didSetSensor:                 true
        case .didUnsetSensor:               false
            
        case .didPushButton:                false
        case .didOccupyBlock:               false
            
        case .didGetSession(_, _):          false
            
        case .stopAllTrainsResetTrack:      false
        case .didReceiveDCCError:           false
        case .didFailToPublishTrainState:   false
        }
    }
    
    // True if the event could have changed signals
    var didChangeSignals: Bool {
        switch self {
        case .didOccupyBlock:               true
        case .didFreeResource:              true
        case .didSetSensor:                 true
        default:                            false
        }
    }

}

