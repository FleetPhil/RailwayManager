//
//  File.swift
//  ModelRailwayHardware
//
//  Created by Phil Diggens on 25/07/2026.
//

import Foundation

struct CBUSMessage {
    var opCode: OpCode
    var device: Int?
    var address: Int?
    var decoder: Int?
    var session: Int?
    var direction: DCCDirection?
    var speed: Int?
    var cv: Int?
    var dataBytes: [UInt8]

    // Init from parameters
    init(opCode: OpCode,
                  device: Int? = nil,
                  address: Int? = nil,
                  decoder: Int? = nil,
                  session: Int? = nil,
                  direction: DCCDirection? = nil,
                  speed: Int? = nil,
                  cv: Int? = nil,
                  dataBytes: [UInt8] = []) {
        self.opCode = opCode
        self.device = device
        self.address = address
        self.decoder = decoder
        self.session = session
        self.direction = direction
        self.speed = speed
        self.cv = cv
        self.dataBytes = dataBytes
    }

    // Description
    var description: String {
        var result: String = ""
        
        if let device { result += "Device: \(device) "}
        if let address { result += "Address: \(address) "}
        if let decoder { result += "Decoder: \(decoder) "}
        if let session { result += "Session: \(session) "}
        if let direction { result += "Direction: \(direction) "}
        if let speed { result += "Speed: \(speed) "}
        if let cv { result += "CV: \(cv) "}
        if dataBytes.isEmpty == false { result += "Data: \(dataBytes.map({ "\($0)"}))"}
        
        return result
    }

}

