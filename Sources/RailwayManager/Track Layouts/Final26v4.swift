//
//  Xmas26.swift
//
//
//  Created by Phil Diggens on 23/10/2024.
//

import Foundation

// Sendable is safe as no changes are made to the layout topology once init is complete
class Final26v4: Layout, @unchecked Sendable {
    override init() {
        super.init()
        
        // Define the track layout
        blocks = [
            Block(id: "A"),
            Block(id: "B"),
            Block(id: "C"),
            Block(id: "D"),
            Block(id: "E"),
            Block(id: "F"),
            Block(id: "G"),
            Block(id: "H"),
            Block(id: "J"),
            Block(id: "K"),
            Block(id: "L"),
            Block(id: "M"),
            Block(id: "N"),
            Block(id: "P"),
            Block(id: "Q"),
        ]
        points = [
            Point(id: 1, address: 74, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 2, address: 59, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight),
            Point(id: 3, address: 72, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 4, address: 73, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 5, address: 58, addressType: .DCCAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 6, address: 51, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight, reversedConnection: true),
            Point(id: 7, address: 56, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight),
            Point(id: 8, address: 71, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 9, address: 54, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight, reversedConnection: true),
            Point(id: 10, address: 61, addressType: .DCCAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 11, address: 50, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight),
            Point(id: 12, address: 57, addressType: .DCCAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 13, address: 53, addressType: .DCCAddress, orientation: .right, defaultPosition: .splitStraight, reversedConnection: true),

            // Crossover
            Point(id: 21, address: 75, addressType: .CBUSAddress, orientation: .right, defaultPosition: .splitStraight),
            Point(id: 22, address: 75, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 23, address: 75, addressType: .CBUSAddress, orientation: .left, defaultPosition: .splitStraight),
            Point(id: 24, address: 75, addressType: .CBUSAddress, orientation: .right, defaultPosition: .splitStraight),
        ]
        
        // The crossover's four points share one accessory address (set it on all four when known) and switch together
        let crossover = [point(21), point(22), point(23), point(24)]
        for crossoverPoint in crossover { crossoverPoint.setGroup(crossover) }

        point(1).setConnection(from: .single, to: .block(block("B")))
        point(1).setConnection(from: .splitStraight, to: .block(block("A")))
        point(1).setConnection(from: .splitBranch, to: .point(point(3), .splitBranch))

        point(2).setConnection(from: .single, to: .block(block("D")))
        point(2).setConnection(from: .splitStraight, to: .block(block("A")))
        point(2).setConnection(from: .splitBranch, to: .point(point(7), .splitBranch))

        point(3).setConnection(from: .single, to: .block(block("E")))
        point(3).setConnection(from: .splitStraight, to: .point(point(4), .splitStraight))
        point(3).setConnection(from: .splitBranch, to: .point(point(1), .splitBranch))

        point(4).setConnection(from: .single, to: .block(block("F")))
        point(4).setConnection(from: .splitStraight, to: .point(point(3), .splitStraight))
        point(4).setConnection(from: .splitBranch, to: .point(point(8), .splitBranch))

        point(5).setConnection(from: .single, to: .block(block("H")))
        point(5).setConnection(from: .splitStraight, to: .block(block("G")))
        point(5).setConnection(from: .splitBranch, to: .block(block("J")))

        point(6).setConnection(from: .single, to: .block(block("H")))
        point(6).setConnection(from: .splitStraight, to: .point(point(7), .splitStraight))
        point(6).setConnection(from: .splitBranch, to: .point(point(11), .splitBranch))

        point(7).setConnection(from: .single, to: .block(block("E")))
        point(7).setConnection(from: .splitStraight, to: .point(point(6), .splitStraight))
        point(7).setConnection(from: .splitBranch, to: .point(point(2), .splitBranch))

        point(8).setConnection(from: .single, to: .block(block("K")))
        point(8).setConnection(from: .splitStraight, to: .point(point(12), .splitStraight))
        point(8).setConnection(from: .splitBranch, to: .point(point(4), .splitBranch))

        point(9).setConnection(from: .single, to: .block(block("L")))
        point(9).setConnection(from: .splitStraight, to: .block(block("Q")))
        point(9).setConnection(from: .splitBranch, to: .block(block("M")))

        point(10).setConnection(from: .single, to: .block(block("P")))
        point(10).setConnection(from: .splitStraight, to: .block(block("Q")))
        point(10).setConnection(from: .splitBranch, to: .block(block("M")))

        point(11).setConnection(from: .single, to: .point(point(13), .single))
        point(11).setConnection(from: .splitStraight, to: .block(block("P")))
        point(11).setConnection(from: .splitBranch, to: .point(point(6), .splitBranch))

        point(12).setConnection(from: .single, to: .block(block("L")))
        point(12).setConnection(from: .splitStraight, to: .point(point(8), .splitStraight))
        point(12).setConnection(from: .splitBranch, to: .block(block("N")))

        point(13).setConnection(from: .single, to: .point(point(11), .single))
        point(13).setConnection(from: .splitStraight, to: .block(block("K")))
        point(13).setConnection(from: .splitBranch, to: .block(block("N")))

        point(21).setConnection(from: .single, to: .block(block("B")))
        point(21).setConnection(from: .splitStraight, to: .point(point(22), .splitStraight))
        point(21).setConnection(from: .splitBranch, to: .point(point(24), .splitBranch))

        point(22).setConnection(from: .single, to: .block(block("C")))
        point(22).setConnection(from: .splitStraight, to: .point(point(21), .splitStraight))
        point(22).setConnection(from: .splitBranch, to: .point(point(23), .splitBranch))

        point(23).setConnection(from: .single, to: .block(block("F")))
        point(23).setConnection(from: .splitStraight, to: .point(point(24), .splitStraight))
        point(23).setConnection(from: .splitBranch, to: .point(point(22), .splitBranch))

        point(24).setConnection(from: .single, to: .block(block("G")))
        point(24).setConnection(from: .splitStraight, to: .point(point(23), .splitStraight))
        point(24).setConnection(from: .splitBranch, to: .point(point(21), .splitBranch))

        
        block("A").setExit(.forward, .point(PointSetting(point: point(1), direction: .splitStraight)))
        block("B").setExit(.forward, .point(PointSetting(point: point(21), direction: .single)))
        block("C").setExit(.forward, .block(block("D")))
        block("D").setExit(.forward, .point(PointSetting(point: point(2), direction: .single)))
        block("E").setExit(.forward, .point(PointSetting(point: point(3), direction: .single)))
        block("F").setExit(.forward, .point(PointSetting(point: point(23), direction: .single)))
        block("G").setExit(.forward, .point(PointSetting(point: point(5), direction: .splitStraight)))
        block("H").setExit(.forward, .point(PointSetting(point: point(6), direction: .single)))
        block("J").setExit(.forward, .point(PointSetting(point: point(5), direction: .splitBranch)))
        block("K").setExit(.forward, .point(PointSetting(point: point(8), direction: .single)))
        block("L").setExit(.forward, .point(PointSetting(point: point(9), direction: .single)))
        block("M").setExit(.forward, .point(PointSetting(point: point(10), direction: .splitBranch)))
        block("N").setExit(.forward, .point(PointSetting(point: point(12), direction: .splitBranch)))
        block("P").setExit(.forward, .point(PointSetting(point: point(11), direction: .splitStraight)))
        block("Q").setExit(.forward, .point(PointSetting(point: point(10), direction: .splitStraight)))

        block("A").setExit(.reverse, .point(PointSetting(point: point(2), direction: .splitStraight)))
        block("B").setExit(.reverse, .point(PointSetting(point: point(1), direction: .single)))
        block("C").setExit(.reverse, .point(PointSetting(point: point(22), direction: .single)))
        block("D").setExit(.reverse, .block(block("C")))
        block("E").setExit(.reverse, .point(PointSetting(point: point(7), direction: .single)))
        block("F").setExit(.reverse, .point(PointSetting(point: point(4), direction: .single)))
        block("G").setExit(.reverse, .point(PointSetting(point: point(24), direction: .single)))
        block("H").setExit(.reverse, .point(PointSetting(point: point(5), direction: .single)))
        block("J").setExit(.reverse, .noExit)
        block("K").setExit(.reverse, .point(PointSetting(point: point(13), direction: .splitStraight)))
        block("L").setExit(.reverse, .point(PointSetting(point: point(12), direction: .single)))
        block("M").setExit(.reverse, .point(PointSetting(point: point(9), direction: .splitBranch)))
        block("N").setExit(.reverse, .point(PointSetting(point: point(13), direction: .splitBranch)))
        block("P").setExit(.reverse, .point(PointSetting(point: point(10), direction: .single)))
        block("Q").setExit(.reverse, .point(PointSetting(point: point(9), direction: .splitStraight)))


        signals = [
            Signal(id: 1, address: 0, location: block("A"), indication: .point(point(2), .splitStraight), direction: .reverse),
            Signal(id: 2, address: 0, location: block("A"), indication: .point(point(1), .splitStraight), direction: .forward),
            Signal(id: 3, address: 0, location: block("B"), indication: .point(point(1), .single), direction: .reverse),
            Signal(id: 4, address: 0, location: block("B"), indication: .point(point(21), .single), direction: .forward),
            Signal(id: 5, address: 0, location: block("C"), indication: .point(point(22), .single), direction: .reverse),
            Signal(id: 6, address: 0, location: block("C"), indication: .block(block("D")), direction: .forward),
            Signal(id: 7, address: 0, location: block("D"), indication: .block(block("C")), direction: .reverse),
            Signal(id: 8, address: 0, location: block("D"), indication: .point(point(2), .single), direction: .forward),
            Signal(id: 9, address: 0, location: block("E"), indication: .point(point(7), .single), direction: .reverse),
            Signal(id: 10, address: 0, location: block("E"), indication: .point(point(3), .single), direction: .forward),
            Signal(id: 11, address: 301, location: block("F"), indication: .point(point(4), .single), direction: .reverse),
            Signal(id: 12, address: 0, location: block("F"), indication: .point(point(23), .single), direction: .forward),
            Signal(id: 13, address: 0, location: block("G"), indication: .point(point(24), .single), direction: .reverse),
            Signal(id: 14, address: 0, location: block("G"), indication: .point(point(5), .splitStraight), direction: .forward),
            Signal(id: 15, address: 0, location: block("H"), indication: .point(point(5), .single), direction: .reverse),
            Signal(id: 16, address: 0, location: block("H"), indication: .point(point(6), .single), direction: .forward),
            // No x17
            Signal(id: 18, address: 0, location: block("J"), indication: .point(point(5), .splitBranch), direction: .forward),
            Signal(id: 19, address: 0, location: block("K"), indication: .point(point(13), .splitStraight), direction: .reverse),
            Signal(id: 20, address: 0, location: block("K"), indication: .point(point(8), .single), direction: .forward),
            Signal(id: 21, address: 0, location: block("L"), indication: .point(point(12), .single), direction: .reverse),
            Signal(id: 22, address: 0, location: block("L"), indication: .point(point(9), .single), direction: .forward),
            Signal(id: 23, address: 0, location: block("M"), indication: .point(point(9), .splitBranch), direction: .reverse),
            Signal(id: 24, address: 0, location: block("M"), indication: .point(point(10), .splitBranch), direction: .forward),
            Signal(id: 25, address: 0, location: block("N"), indication: .point(point(13), .splitBranch), direction: .reverse),
            Signal(id: 26, address: 0, location: block("N"), indication: .point(point(12), .splitBranch), direction: .forward),
            Signal(id: 27, address: 0, location: block("P"), indication: .point(point(10), .single), direction: .reverse),
            Signal(id: 28, address: 0, location: block("P"), indication: .point(point(11), .splitStraight), direction: .forward),
            Signal(id: 29, address: 0, location: block("Q"), indication: .point(point(9), .splitStraight), direction: .reverse),
            Signal(id: 30, address: 0, location: block("Q"), indication: .point(point(10), .splitStraight), direction: .forward),
        ]
            
        // Sensor location start/end relative to the forward direction
        sensors = [
            Sensor(id: 1, address: 142, location: .start(block("A"), 10)),
            Sensor(id: 2, address: 127, location: .end(block("A"), 10)),

            Sensor(id: 3, address: 103, location: .start(block("B"), 10)),
            Sensor(id: 4, address: 107, location: .end(block("B"), 10)),

            Sensor(id: 5, address: 164, location: .start(block("C"), 10)),
            Sensor(id: 6, address: 168, location: .end(block("C"), 10)),

            Sensor(id: 7, address: 166, location: .start(block("D"), 10)),
            Sensor(id: 8, address: 148, location: .end(block("D"), 10)),

            Sensor(id: 9, address: 144, location: .start(block("E"), 10)),
            Sensor(id: 10, address: 125, location: .end(block("E"), 10)),

            Sensor(id: 11, address: 102, location: .start(block("F"), 10)),
            Sensor(id: 12, address: 108,location: .end(block("F"), 10)),

            Sensor(id: 13, address: 124, location: .start(block("G"), 10)),
            Sensor(id: 14, address: 163, location: .end(block("G"), 10)),

            Sensor(id: 15, address: 167, location: .start(block("H"), 10)),
            Sensor(id: 16, address: 147, location: .end(block("H"), 10)),

            Sensor(id: 17, address: 121, location: .start(block("J"), 10)),
            Sensor(id: 18, address: 161,location: .end(block("J"), 10)),

            Sensor(id: 19, address: 143, location: .start(block("K"), 10)),
            Sensor(id: 20, address: 126, location: .end(block("K"), 10)),

            Sensor(id: 21, address: 101, location: .start(block("L"), 10)),
            Sensor(id: 22, address: 106, location: .end(block("L"), 10)),

            Sensor(id: 23, address: 122, location: .start(block("M"), 10)),
            Sensor(id: 24, address: 145, location: .end(block("M"), 10)),
            
            Sensor(id: 25, address: 141, location: .start(block("N"), 10)),
            Sensor(id: 26, address: 128, location: .end(block("N"), 10)),

            Sensor(id: 27, address: 165, location: .start(block("P"), 10)),
            Sensor(id: 28, address: 146, location: .end(block("P"), 10)),

            Sensor(id: 29, address: 123, location: .start(block("Q"), 10)),
            Sensor(id: 30, address: 162, location: .end(block("Q"), 10)),

        ]
        // Parallel platforms: a train may stop in either
        alternativeEndBlocks = [
            block("A"): [block("E")],
            block("E"): [block("K")],
            block("K"): [block("N")],
        ]
        
        // Stations
        stations = [
            Station(name: "Zürich HB", platforms: [1: block("A"), 2: block("E")]),
            Station(name: "Hardbrücke", platforms: [1: block("K"), 2: block("N")]),
            Station(name: "Geneva", platforms: [1: block("C"), 2: block("G")]),
            Station(name: "Bern", platforms: [1: block("Q")]),
            Station(name: "Zermatt", platforms: [1: block("M")]),
            Station(name: "St. Moritz", platforms: [1: block("J")]),
        ]

        buildLayout()
    }
}

