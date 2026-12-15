//
//  RoutineParams.swift
//  RailwayManager
//
//  A layout's routes and routines, read from JSON.
//

import Foundation

// A route in the routes file. Segments have the same fields as in an MQTT route request.
// In JSON, startBlock is required and initialDCCDirection optional:
// {"id": 1, "startBlock": "A", "segments": [{"toBlock": "B", "direction": "forward"}]}
struct RouteDefinition: Codable, Sendable {
    var id: Int
    var startBlock: String                      // The block the train must be in to run the route
    var initialDCCDirection: DCCDirection?      // Keep the train's current facing if nil
    var segments: [MQTTManager.RouteParams.SegmentParams]
}

// A routine in the routes file: the ids of the routes it runs in order.
// In JSON, repeat (default 1) and interval (default 0) are optional: {"name": "shuttle", "routes": [1, 2]}
struct RoutineParams: Codable, Sendable {
    var name: String
    var routes: [Int]
    var repeatCount: Int?           // 0 means until shutdown
    var interval: TimeInterval?     // Seconds between runs

    enum CodingKeys: String, CodingKey {
        case name, routes, interval
        case repeatCount = "repeat"
    }
}

// The contents of a routes file
struct RouteFileParams: Codable, Sendable {
    var routes: [RouteDefinition]
    var routines: [RoutineParams]
}

// The routines that can be run on the layout, loaded once at startup
struct RoutineBook: Sendable {
    let routines: [String: Routine]

    // A layout with no routines
    init() {
        routines = [:]
    }

    // Throws if the parameters are not valid for the layout
    init(_ params: RouteFileParams, layout: Layout) throws {
        let routes = try Self.makeRoutes(params.routes, layout: layout)
        routines = try Self.makeRoutines(params.routines, routes: routes)
    }
}

// MARK: Loading
extension RoutineBook {
    // The file for a layout, e.g. routes-window.json, named after the -layout value
    private static func resourceName(_ layoutName: String) -> String {
        "routes-\(layoutName)"
    }

    // Used when no path is given, if it exists
    static func defaultFileURL(layoutName: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".railwaymanager/\(resourceName(layoutName)).json")
    }

    // Load the routines from the JSON file at path (~ allowed) if given, otherwise from the layout's default
    // file if it exists, otherwise from the layout's file built into the app. A layout with none has no routines
    static func load(path: String?, layoutName: String, layout: Layout) throws -> RoutineBook {
        let defaultURL = defaultFileURL(layoutName: layoutName)
        let url: URL
        if let path {
            url = URL(filePath: NSString(string: path).expandingTildeInPath)
        } else if FileManager.default.fileExists(atPath: defaultURL.path) {
            url = defaultURL
        } else if let bundledURL = Bundle.module.url(forResource: resourceName(layoutName), withExtension: "json") {
            url = bundledURL
        } else {
            log.info("No routes file for layout \(layoutName): no routines")
            return RoutineBook()
        }

        do {
            let params = try JSONDecoder().decode(RouteFileParams.self, from: Data(contentsOf: url))
            let book = try RoutineBook(params, layout: layout)
            log.info("Loaded \(book.routines.count) routines from \(url.path)")
            return book
        } catch {
            throw TrainError.routineFileError("Can't load \(url.path): \(error)")
        }
    }
}

// MARK: Validation
extension RoutineBook {
    // Route ids must be unique, every block in the layout, and each segment must have a path from where
    // the one before ends (the first from the start block). Points are checked when the route is run
    private static func makeRoutes(_ definitions: [RouteDefinition], layout: Layout) throws -> [Int: Route] {
        var routes: [Int: Route] = [:]
        for definition in definitions {
            let name = "Route \(definition.id)"
            guard routes[definition.id] == nil else {
                throw TrainError.routineFileError("\(name) is defined more than once")
            }
            guard definition.segments.isEmpty == false else {
                throw TrainError.routineFileError("\(name) has no segments")
            }
            guard layout.hasBlock(definition.startBlock) else {
                throw TrainError.routineFileError("\(name): unknown start block \(definition.startBlock)")
            }
            let startBlock = layout.block(definition.startBlock)

            let segments = try definition.segments.map { try $0.segment(in: layout, routeID: definition.id) }
            for segment in segments {
                if case .fixed(let seconds) = segment.waitTime, seconds < 0 {
                    throw TrainError.routineFileError("\(name): wait times must not be negative")
                }
            }
            let route = Route(id: definition.id, startBlock: startBlock, segments: segments, initialDCCDirection: definition.initialDCCDirection)
            for (fromBlock, segment) in zip(route.segmentStartBlocks, segments) {
                do {
                    _ = try segment.nominalPath(from: fromBlock, in: layout)
                } catch {
                    throw TrainError.routineFileError("\(name): no path from \(fromBlock) \(segment.direction) to \(segment.toBlock): \(error)")
                }
            }

            routes[definition.id] = route
        }
        return routes
    }

    // Names must be unique and usable in -routine <name>:<trainID>; every route listed must be defined;
    // repeat and interval must not be negative; each route must start in the block the one before ends in,
    // and for a routine that runs more than once, the first must start where the last ends
    private static func makeRoutines(_ params: [RoutineParams], routes: [Int: Route]) throws -> [String: Routine] {
        var routines: [String: Routine] = [:]
        for routine in params {
            let name = "Routine '\(routine.name)'"
            guard routine.name.isEmpty == false, routine.name.contains(":") == false else {
                throw TrainError.routineFileError("\(name): a name must not be empty or contain ':'")
            }
            guard routines[routine.name] == nil else {
                throw TrainError.routineFileError("\(name) is defined more than once")
            }
            guard routine.routes.isEmpty == false else {
                throw TrainError.routineFileError("\(name) has no routes")
            }
            let routineRoutes = try routine.routes.map { id in
                guard let route = routes[id] else {
                    throw TrainError.routineFileError("\(name): route \(id) is not defined")
                }
                return route
            }
            let repeatCount = routine.repeatCount ?? 1
            let interval = routine.interval ?? 0
            guard repeatCount >= 0, interval >= 0 else {
                throw TrainError.routineFileError("\(name): repeat and interval must not be negative")
            }
            var linked = Array(zip(routineRoutes, routineRoutes.dropFirst()))
            if repeatCount != 1, let first = routineRoutes.first, let last = routineRoutes.last {
                linked.append((last, first))
            }
            for (previous, next) in linked where previous.endBlock != next.startBlock {
                throw TrainError.routineFileError("\(name): route \(next.id) starts from \(next.startBlock) but route \(previous.id) before it ends in \(previous.endBlock)")
            }
            routines[routine.name] = Routine(name: routine.name, routes: routineRoutes, repeatCount: repeatCount, interval: interval)
        }
        return routines
    }
}
