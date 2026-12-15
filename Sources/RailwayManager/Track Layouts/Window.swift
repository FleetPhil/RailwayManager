//
//  TestLoop2.swift
//  RailwayManager
//
//  Created by Phil Diggens on 01/10/2026.
//

import Foundation

// Window layout with a straight run
//

// Sendable is safe as no changes are made to the layout topology once init is complete
class Window: Layout, @unchecked Sendable {
    override init() {
        super.init()

        blocks = [
            Block(id: "A", length: 80),
            Block(id: "B", length: 60),
            Block(id: "C", length: 60),
        ]
        points = [
        ]

        block("A").setExit(.forward, .block(block("B")))
        block("B").setExit(.forward, .block(block("C")))
        block("C").setExit(.forward, .noExit)

        block("A").setExit(.reverse, .noExit)
        block("B").setExit(.reverse, .block(block("A")))
        block("C").setExit(.reverse, .block(block("B")))

        signals = [
        ]

        // Sensor location start/end relative to the forward direction
        sensors = [
            Sensor(id: 1, address: 202, location: .single(block("A"))),
            Sensor(id: 2, address: 201, location: .single(block("C"))),
            Sensor(id: 3, address: 203, location: .single(block("B"))),
        ]
        stations = [
            Station(name: "Sth Warnborough", platforms: [1: block("A")]),
            Station(name: "Odiham", platforms: [1: block("B")]),
            Station(name: "Hook", platforms: [1: block("C")]),
        ]
        initialTrainBlocks = [3: block("A")]

        buildLayout()
    }
}
