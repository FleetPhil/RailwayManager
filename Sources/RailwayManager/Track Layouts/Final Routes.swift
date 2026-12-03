//
//  File.swift
//  RailwayManager
//
//  Created by Phil Diggens on 04/08/2026.
//

import Foundation

extension RailwayManager {
    // The named routines available on the layout, started with -routine <name>:<trainID>
    static func routines(for layout: Layout) -> [String: Routine] {
        switch layout {
        case is Final26v4:
            guard let route4 = try? finalRoute4(layout: layout) else { return [:] }
            return [
                "r4": Routine(name: "r4", routes: [route4], repeatCount: 1, interval: 30),
            ]

        case is Window:
            guard let windowRoute = try? windowRoute(layout: layout) else { return [:] }
            return [
                "window": Routine(name: "window", routes: [windowRoute], repeatCount: 5, interval: 30),
            ]

            
        default:
            return [:]
        }
    }

    
    // MARK: Final26v4 routes
    // From J (where train 1 starts) to A forward, then reverse into J
    private static func finalRoute4(layout: Layout) throws -> Route {
        let segment1 = Segment(toBlock: layout.block("A"), direction: .forward, waitTime: .halt)
        let segment2 = Segment(toBlock: layout.block("J"), direction: .reverse, waitTime: .halt)
        let route4 = Route(id: 4, segments: [segment1, segment2])
        
        log.info("Route is \(route4)")
        
        return route4
    }
    
    // MARK: Window routes
    
    // From A (where train 1 starts) to B, then back to A
    private static func windowRoute(layout: Layout) throws -> Route {
        let segment1 = Segment(toBlock: layout.block("B"), direction: .forward, waitTime: .station)
        let segment2 = Segment(toBlock: layout.block("A"), direction: .reverse, waitTime: .station)
        let windowRoute = Route(id: 1, segments: [segment1, segment2])
        
        log.info("Route is \(windowRoute)")
        return windowRoute
    }


}
