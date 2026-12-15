//
//  Station.swift
//  RailwayManager
//

import Foundation

// A station: a name and one or more platforms, each platform being one block.
// Defined in the layout's init, then immutable
struct Station: Sendable {
    struct Platform: Sendable {
        let number: Int
        let block: Block
    }

    let name: String
    let platforms: [Platform]

    // Platforms given as platform number -> block, e.g. Station(name: "Central", platforms: [1: block("A"), 2: block("B")])
    // Stored in platform number order
    init(name: String, platforms: [Int: Block]) {
        self.name = name
        self.platforms = platforms.sorted(by: { $0.key < $1.key }).map({ Platform(number: $0.key, block: $0.value) })
    }
}
