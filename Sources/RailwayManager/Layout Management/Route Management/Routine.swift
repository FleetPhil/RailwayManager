//
//  Routine.swift
//  RailwayManager
//
//  A named sequence of routes run in order by one train, optionally repeated.
//

import Foundation

struct Routine: Sendable {
    let name: String
    let routes: [Route]
    let repeatCount: Int            // Number of times the sequence is run; 0 means until shutdown
    let interval: TimeInterval      // Minimum seconds after a run ends before the next run, which starts on a whole minute

    init(name: String, routes: [Route], repeatCount: Int = 1, interval: TimeInterval = 0) {
        self.name = name
        self.routes = routes
        self.repeatCount = repeatCount
        self.interval = interval
    }

    // Run the routes in order, back to back, for each repeat
    // A route that fails to start or ends in error aborts the routine, and a stop all ends it.
    // Before each route, and before the wait between runs, the train's next departure is published
    // (route and time) for departure boards; it is cleared when the routine ends.
    func run(train: Train, layoutManager: LayoutManager) async throws {
        do {
            try await runRoutes(train: train, layoutManager: layoutManager)
        } catch {
            await MQTTManager.shared.clearTrainDeparture(train: train)
            throw error
        }
        await MQTTManager.shared.clearTrainDeparture(train: train)
    }

    private func runRoutes(train: Train, layoutManager: LayoutManager) async throws {
        let stops = await layoutManager.stopAllCount
        var run = 0
        while repeatCount == 0 || run < repeatCount {
            run += 1
            log.info("Routine \(name): train \(train.id) starting run \(run)" + (repeatCount == 0 ? "" : " of \(repeatCount)"))

            for route in routes {
                try Task.checkCancellation()
                guard await layoutManager.stopAllCount == stops else { return logStopped(train) }
                log.info("Routine \(name): train \(train.id) starting route \(route.id) of run \(run)")
                await announce(route, train: train, departingAt: Date())
                try await layoutManager.runRouteAndWait(route: route, train: train, unlessStoppedSince: stops)
                guard await layoutManager.stopAllCount == stops else { return logStopped(train) }
            }

            let moreRuns = repeatCount == 0 || run < repeatCount
            if moreRuns && interval > 0, let first = routes.first {
                // The next run starts at the first whole minute at least the interval from now
                let nextRun = Self.startOfMinute(onOrAfter: Date().addingTimeInterval(interval))
                log.info("Routine \(name): train \(train.id) waiting until \(nextRun.formatted(date: .omitted, time: .standard)) for the next run")
                await announce(first, train: train, departingAt: nextRun)
                try await Task.sleep(for: .seconds(max(0, nextRun.timeIntervalSinceNow)))
            }
        }
        log.info("Routine \(name): train \(train.id) complete")
    }

    // Publish the route the train runs next and when it sets off
    private func announce(_ route: Route, train: Train, departingAt departAt: Date) async {
        await MQTTManager.shared.sendTrainDeparture(train: train, routine: name, route: route, departAt: departAt)
    }

    // The time rounded up to a whole minute (unchanged if it is one)
    static func startOfMinute(onOrAfter date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.up) * 60)
    }
    
    private func logStopped(_ train: Train) {
        log.info("Routine \(name): train \(train.id) ended by stop all")
    }
}
