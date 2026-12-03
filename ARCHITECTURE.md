# RailwayManager — Architecture Summary

_Snapshot of the codebase as of 30 Sep 2026 (HEAD `e52c46b` "Commit outstanding changes"). Intended as the baseline for future changes._

## 1. What it is

A Swift 6 command-line controller for a model railway (the "Final26" layout, currently `Final26v4`). It:

- drives **trains, points and signals** over **CBUS** (MERG CAN bus) via a CANUSB4 serial adapter, using DCC for locos and accessory decoders;
- receives **sensor events** (train detection, north/south orientation) back from CBUS;
- runs **routes** (sequences of block-to-block segments) for one or more trains concurrently, with block reservation, point locking, direction locks and automatic signalling;
- publishes **telemetry** (block/point/signal/train state and layout topology) to an **MQTT** broker and receives **route commands** from MQTT.

Package: `swift-tools-version 6.1`, Swift language mode 6, platforms macOS 15 / iOS 16 (Linux code paths also exist). Single executable target `RailwayManager`.

Dependencies: SwiftSerial, swift-argument-parser, SwiftyBeaver (logging, global `log`), mqtt-nio. SunCalc is declared but not used.

~7,200 lines (about 5,000 of code, excluding comments and blank lines) across 51 Swift files.

## 2. Folder map

| Folder | Contents |
|---|---|
| `Managers/` | `RailwayManager` (@main, CLI, startup, MQTT route intake, console commands), `LayoutManager` (actor – central event loop, layout lifecycle), `RouteOperator` (actor – one per train, executes a route) |
| `Layout Elements/` | Static topology model: `Layout` base class, `Block`, `Point`, `Signal`, `Sensor`, `BlockDirection` |
| `Layout Management/Route Management/` | `Route`, `Segment` (+ `WaitTime`), `Routine` (named sequence of routes, `repeatCount` (0 = until shutdown), `interval` seconds between runs), `TrackResource`, `LayoutRoute.swift` (graph building, `Layout.path()`, `layoutIsValid()`) |
| `Layout Management/Path/` | `Path`, `PathItem` |
| `Layout Management/Layout State Management/` | `LayoutEvent` + `LayoutEventHub`, `LayoutTrackStateService` (actor – all mutable track state), `BlockRuntimeState` (block and point runtime states, `DirectionLock`), `LayoutTrackSnapshot` |
| `Layout Management/Signals/` | `SignalTrackState` (per-signal aspect logic), `SignalCoordinator` (whole-layout refresh, distant & diverging aspects) |
| `Layout Management/Train control/` | `LayoutTrainController` (actor – train state/direction, DCC commands), `DCCSessionStore`, `TrainRuntimeState` |
| `Train/`, `Params/` | `Train`, `TrainSpeed`, `TrainSensor`; `TrainParams`, `TrainSpeeds`, `TrainSpeedSetting`, `TrainStartFunction`, `TrainStopFunction`, `TrainRoster` |
| `Track Layouts/` | Concrete layouts: `Final26v4` (`-layout Final26v4`, the default and the layout being built: 15 blocks A–Q, 13 points plus a crossover of 4 (21–24), 30 sensors; signal and non-crossover point addresses are placeholders (0), no block lengths), `TestLoop2` (reversing-loop test layout with stubs S1/S2, dummy addresses, block lengths, no built-in route), `Window` (`-layout window`: blocks A and B, no points or signals, one sensor each); `Final Routes` (`routines(for:)`: named routines per layout) |
| `MQTTManager/` | `MQTTManager` actor – telemetry publish, topology, route-request subscription, `RouteParams` |
| `ModelRailwayHardware/` | Hardware abstraction: `HardwarePoint`/`DCCHardwarePoint`/`CBUSHardwarePoint`, `HardwareSignal`/`CBUSHardwareSignal`, `HardwareTrain`/`CBUSHardwareTrain`, `DCCDirection`, `Led`, `Light`, `EventBus<T>`, `CBUSManager` (+ serial discovery, message encode/decode, op codes) |
| `Diagnostics/` | `printStatus()` dump of a snapshot |
| `Errors/` | `TrainError` (with `isFatal`) |
| `Extensions/` | Array `isUnique`, a `Queue`, async Sequence helpers, String helpers |
| `Resources/` | `trains.json` (built-in train roster, see section 4) |

## 3. Runtime architecture

```
            CLI flags (-noMQTT -noCBUS -noDCC -layout -trains -routine -test --mqtt-host --mqtt-port --log-level)
                                   │
                          RailwayManager.run()
                                   │  builds the -layout layout (default Final26v4),  validates, connects MQTT, opens CBUS
                                   ▼
MQTT /railway/route ──► monitorRouteRequests ──► LayoutManager.runRoute(route, train)
console (sn/ss/x/st/dp) ──► LayoutEventHub                    │
                              ▲   │ (AsyncStream)          ▼
CBUS serial ─► CBUSManager.CBUSEvents ─┘   └─► LayoutManager.processEvent ─► RouteOperator (per train)
                                                          │                         │
                                                          ▼                         ▼
                                          LayoutTrackStateService  ◄──────────  reserve / set state
                                          (blocks, points, signals, locks)
                                                │            │
                                   LayoutTrainController   SignalCoordinator (every 0.2 s)
                                   (DCC sessions, speed)          │
                                                │                 ▼
                                             CBUSManager ◄── Signal/Point hardware
                                                │
                                        MQTTManager (telemetry, /railway/state, /railway/topology, /railway/trains, /railway/result)
```

### Concurrency model
- Everything mutable is inside **actors**: `LayoutManager`, `RouteOperator`, `LayoutTrackStateService`, `LayoutTrainController`, `DCCSessionStore`, `CBUSManager`, `MQTTManager`, `LayoutEventHub`/`EventBus`, `Led`, `Light`.
- Topology classes (`Layout`, `Block`, `Point`) are `@unchecked Sendable`: mutated only during `init`, then treated as immutable. `Layout.buildLayout()` **must** be called at the end of every subclass `init`.
- Singletons: `CBUSManager.shared`, `MQTTManager.shared`, `LayoutEventHub.shared`, `Led.shared`.
- `GlobalOptions` holds `nonisolated(unsafe)` statics set once at startup.
- `LayoutManager` spawns a new `Task` **per event** so long-running handlers (e.g. waiting for a DCC session) don't block the loop. Consequence: events can be processed concurrently/out of order; actors serialise access but interleave at every `await` (reentrancy).
- `LayoutTrackStateService.reservePathItem` has an explicit **no-await critical section** for check-and-reserve to prevent two trains reserving the same resources: the block state, direction locks and point reservations are all set synchronously (`removeDirectionLock`, `addDirectionLock`, `updatePointReservation`), and their MQTT telemetry is sent after the section, in the same order.

### Background tasks (started in `LayoutManager.init`)
1. Event loop over `LayoutEventHub` (`eventLoopTask`).
2. CBUS event pump → `LayoutEventHub` (`cbusEventTask`).
3. DCC keep-alive every 3 s (`keepAliveTask`; the only keep-alive loop; each session's failure is logged without stopping the rest).
4. Signal refresh every 0.2 s, only when not dormant (`signalRefreshTask`).

## 4. Domain model

### Topology (static)
- **Block** – id string; optional `length` (cm, used for the loop-length check); `blockExit[.forward/.reverse]` = `.block(Block)`, `.point(PointSetting)`, `.noExit`, `.unknown`; `isUnMonitored` blocks are passed through for signalling.
- **Point** – id, DCC address (`DCCHardwarePoint`, optional `reversedConnection`), `branchOrientation` (left/right, used for signal route indication), `connections[.single/.splitStraight/.splitBranch]` → block or another point (back-to-back points supported), optional `defaultPosition` (restored when freed).
- **Point groups** – `Point.group` lists the other points that share an actuator (one accessory address, e.g. the Final26v4 Kato double crossover, points 21–24). Members must have the same address and list each other (`layoutIsValid`). `makeBlockRoutes` adds every member to a block route that sets a grouped point to branch (`settingsIncludingGroups`), so such a route reserves the whole unit and conflicts with every other route through it; a straight route reserves only its own points, so B↔C and F↔G can run together. `setDirectionForPoint` updates the stored state of all members, sends one hardware command (a group reset commands only the lowest-id member) and publishes each member's state.
- **Signal** – location block, direction, `indication` (`.block` or `.point(point, leg)`), CBUS address (0 = dummy, not driven). Home + distant aspects: `off/stop/go/right/left`.
- **Sensor** – id, CBUS address, `SensorLocation` `.start/.end(block, gap)` (relative to forward), `.single`, `.station`. Events carry north/south orientation which, with train direction and `Train.trainFrontSensorOrientation`, determines whether the **front or rear** of the train tripped it.
- **BlockDirection** – `forward`/`reverse` travel direction relative to a block's own orientation (forward = towards the block's forward exit). Currently every layout is defined so all blocks share one orientation.
- **DCCDirection** – `forward`/`reverse` commanded to the loco decoder (loco-relative), used by the hardware layer (`HardwareTrain`, `CBUSMessage`, `CBUSManager.powerTrain`) and for working out which end of the train tripped a sensor. `LayoutTrainController.dccDirection(_:)` is the only conversion from `BlockDirection`: DCC forward when the train's travel direction matches its **facing**, otherwise DCC reverse. The inverse, `setTrainFacing(_:dccDirection:travelling:)`, sets the facing from a DCC direction and travel direction (used for a route's initial DCC direction).
- **Facing** – per train, the block direction the loco travels in when commanded DCC forward (`LayoutTrainController.trainFacing`, set with `setTrainFacing`). Defaults to forward, so on layouts without loops DCC direction always equals travel direction. When the front of a train enters a block across a loop closure (a path item with `fromDirection != toDirection`), `RouteOperator.processOccupiedRouteBlock` calls `crossOrientationChange`, which flips both the train's direction and its facing so the DCC direction is unchanged. Facing persists across routes. A route's optional `initialDCCDirection` sets it at the start (`RouteOperator.resetRoute`): facing = the first segment's direction if DCC forward, otherwise its opposite. The train's direction (`trainDirections`) is its travel direction in the block the front is in.
- **Initial train blocks** – `Layout.initialTrainBlocks` (train id → block), set in the layout's `init`: where each train starts (Final26v4 puts train 1 in J, where its built-in route starts, and train 2 in E; TestLoop2 puts train 1 in S1). Checked against the roster at startup by `checkInitialTrainBlocks` (train known, block in the layout, no block used twice; failure is fatal), then each train is placed with `LayoutManager.placeTrain`.
- **Alternative end blocks** – `Layout.alternativeEndBlocks` (block → alternatives in order of preference), set in the layout's `init`: blocks a segment to the block may end in instead (Final26v4: E for A, K for E, and N for K). One way, so each direction is listed. `endBlocks(for:)` is the block followed by its alternatives. Checked by `layoutIsValid()` (blocks known, no block its own alternative, no duplicates). Used by `RouteOperator` when a segment's `toBlock` has no clear path (section 5).

### Derived at `buildLayout()`
- `blockRoutes` – every legal block→block transition per direction with the point settings required, found by `makeBlockRoutes()` walking point chains (facing → both legs, trailing → single). Each route also records `toDirection`, the travel direction on entering `toBlock`, derived by `Block.entryDirection(through:)` from which of `toBlock`'s own exits the connection arrives through (arriving via its forward exit = travelling reverse). It differs from `direction` only across a loop closure; `BlockRoute.description` shows it (`-> dir`) only then.
- `Layout.path(from:to:direction:)` – BFS shortest path over (block, travel direction) vertices, with each block route an edge from `fromBlock`/`direction` to `toBlock`/`toDirection` (edges tried in `blockRoutes` order), from the start block in the given direction to the target block in either direction → `Path` (starting direction) of `PathItem`s (from, to, fromDirection, toDirection, pointSettings). The directions differ only across a loop closure. `path(from:to:direction:isBlocked:)` is the same search skipping any block route for which `isBlocked` returns true.
- `layoutIsValid()` – logs "Layout <name> is valid" on success; consistency checks (exits, point connections symmetric, every block→block link and point→block leg matched by exactly one exit on the receiving block, each signal's indication equal to its block's exit in the signal's direction, plus a non-fatal warning for any block exit that leads on without a signal, signals/sensors reference known items, no non-zero hardware address shared by two sensors, by two signals or by two points (0 is a placeholder and may repeat), no duplicate point settings). Failure is fatal at startup.

### Routes
- `Route` = id + `[Segment]` (+ optional `initialDCCDirection`); `Segment` = `toBlock`, `direction` (travel direction in the block the segment starts from) + optional `WaitTime` (`fixed(s)`, `halt` 5 s, `station` 10 s, `terminus` 20 s) + `stopAt` (`StopPosition`: `end`, the default, stops when the front reaches the stop sensor; `entered` stops as soon as the train is wholly in `toBlock`, when the rear passes its start sensor). A route has no start block: it starts from the block the train is in (its `lastKnownBlock`), and each later segment starts where the previous one ended (`Route.segmentStartBlocks(from:)`). A direction change happens between segments. Segments hold no path: `RouteOperator` works out each path item as the train runs (section 5). `Route.validate(from:in:)` rejects a route with no segments or a segment with no path from where it starts (`Segment.nominalPath(from:in:)`, the shortest path ignoring other trains).
- Routes arrive via MQTT (`RouteParams`: command, routeID, trainID, optional `initialDCCDirection` (`"forward"`/`"reverse"`; omitted keeps the train's current facing), segments `{toBlock,direction,waitTime,stopAt}` (`stopAt` optional, `"end"` or `"entered"`, default end); a `fromBlock` key from an older sender is ignored), each `toBlock` checked to be a layout block or, for test runs, the `rr` console command or a routine (`-noMQTT` only means MQTT is not connected; it starts nothing). `LayoutManager.runRoute` takes the start block from the train's `lastKnownBlock`, rejecting the route (`invalidRoute`, "place it with tb") if it is not known, then calls `Route.validate(from:in:)` and `Route.checkLoopLengths(for:from:in:)` (see section 11, loop reservation).
- Routines: `-routine <name>:<trainID>` (repeatable; names come from `routines(for:)` in `Final Routes.swift`; one routine per train, duplicates rejected at startup) run concurrently, each in its own Task. `Routine.run` calls `LayoutManager.runRouteAndWait` per route (waits for `.didEndRoute`, throws if the route operator enters `.error`); a failure aborts that routine only. The interval is the gap after a run ends. To add a routine, add it to `routines(for:)`. `-test <routine>` (repeatable; each routine must also be given with `-routine`) starts a `TrainSimulator` (`Managers/TrainSimulator.swift`) for that routine's train, so several `-test` routines test concurrent operation. It polls the track snapshot (`LayoutManager.trackSnapshot()`) and, only while the train is moving (`TrainRuntimeState.isMoving`), emits for the block the front is in, in order: rear at the block's start sensor (if a block is being vacated), front at the end sensor, rear at the end sensor (after a settle check that the train has not stopped), then front at the start sensor of the block reserved for the train; the sensor orientation comes from `LayoutManager.sensorOrientation(of:for:)` (the inverse of `trainSensorLocationForOrientation`). Each delay (`TrainSimulator.Delays`: clear 1s, block 5s, settle 1s, enter 5s) is measured from the last event and restarts whenever the train is seen not moving, so a train held for a resource, a timer or a stop emits nothing until it moves again. Progress resets when the train is idle, so a repeating routine is simulated across runs. A simulator stops for good when the layout enters `.error`.
- MQTT commands: `1` runRoute, `2` stopAllTrains (reset track), `3` endManager.

### Runtime state (`LayoutTrackStateService`)
- Block: `vacant | reserved(train, direction) | occupied(train, direction) | vacating(train, direction)`, transitions validated in `setStateForBlock`; freeing a block publishes `didFreeResource(.block)`. The direction is the train's travel direction in that block, set from the path item (`fromDirection`/`toDirection`) or, for the start block, the route's initial direction. When a new segment reverses the train, `reverseTravelDirection(of:)` flips the direction in every block it holds. `snapshot.travelDirection(in:)` reads the direction from the block state. MQTT telemetry does not include it.
- Placing a train: `LayoutManager.placeTrain(_:in:)` puts an idle train (no active route) in a block not held by another train: it frees any other blocks the train holds, sets the train `idle(block)` and occupies the block in the train's direction (forward if it has none). Used at startup for the layout's initial train blocks and by the console `tb` command. After a stop-all reset (all blocks vacant) each train's last known block is occupied again.
- Point: direction, `reservedByTrain`, `freeWithBlock` (points are released when the block they were reserved from is freed).
- **Direction locks** (`DirectionLock`: train + direction): when a train reserves a block, all vacant contiguous blocks ahead (up to the next point) are locked with the travel direction in each block (from `contiguousBlocks()` starting at the path item's `toDirection`). A train can't reserve a block if another train holds a lock in the opposite direction on it or any block contiguous beyond it; the reserving train's own locks are ignored, since they may be left from before it reversed. The check uses only stored lock directions, so it no longer awaits the train controller before the critical section.
- Signals: cached `(home, distant)`; recomputed from a `LayoutTrackSnapshot`.

### Train runtime (`LayoutTrainController`)
- `TrainRuntimeState`: `idle(Block?)` (the block the train is in, nil if not known), `running(item), waiting, stoppingForResource(resource, item), stoppedForResource(resource, item), stoppingForTimer, stoppedAtSensor`. `lastKnownBlock` gives the train's front block from any state (from the path item or sensor; nil for `waiting`). Routes set `idle` with the start block (`resetRoute`, the block the train was already in) or the stop sensor's block (`endRoute`); `activateSession` and `stopAllTrains` keep the last known block, so it survives a shutdown, an error or a stop-all reset (when block states are reset to vacant but the train has not moved). MQTT train state shows `Idle (B)`, or `Idle` if the block is not known.
- DCC sessions: `requestSession` (RLOC) → PLOC arrives as `didGetSession` → `activateSession`; ERR "session in use" → `sessionAllocated` → steal (GLOC). Commands wait up to 5 s for a session, then throw `noDCCSession`.
- Speeds: `TrainSpeed` `stop/slow/normal/fast/manual` mapped to power per train by `TrainSpeeds` (slow, normal and fast each a power and a speed in cm/s, used for station stop timing; stop is always zero, a manual speed is its own power).
- Roster: `TrainRoster` (the `Train`s built once from `TrainParams`, looked up with `train(id:)`) is loaded at startup by `TrainRoster.load(path:)` and held by `LayoutManager.trains`. It is read from the JSON file given with `-trains <path>`, otherwise `~/.railwaymanager/trains.json` if it exists, otherwise the built-in `Resources/trains.json`. Each train: `id`, `name`, DCC `address`, `length` (cm), `speeds` (`slow`/`normal`/`fast`, each `{power, speed}`) and optional `startFunctions` and `stopFunctions` (`{function, delay, description?, latching?, enabled?}`; a function with `"enabled": false` is kept in the file but not run). `latching` (optional, same for start and stop functions) sets how a function is switched: absent is momentary (sent on, then off after the `delay`), `"on"` sends it on, waits the `delay` and leaves it on, `"off"` sends it off, then waits the `delay`. The light (F0) is not automatic: give a train a latching `"on"` start function 0 and a latching `"off"` stop function 0. Start functions run in a separate task when a route starts, before the train moves off. Stop functions run inline in `RouteOperator.endRoute` after the train has stopped, its blocks are freed and any segment `waitTime` has elapsed, and before the session is released, so the route stays `.ending` until they finish. The roster is validated on loading (ids and addresses unique, lengths and speeds positive, power 0–100 and not decreasing from slow to fast, delays not negative, for both start and stop functions); a missing, unreadable or invalid file given or found is fatal at startup (`TrainError.trainRosterError`).

## 5. Route execution flow (`RouteOperator`)

1. `LayoutManager.runRoute` creates/reuses the train's operator → `resetRoute(route:startBlock:)` (checks the operator is not active, stores the start block — the train's `lastKnownBlock` — requests DCC session, marks start block occupied) → publishes `didStartRoute`.
2. `handleStartRouteEvent`: state `.starting`, set direction, stop; run the train's start functions (sounds) in a separate task, then `.active` and `processOccupiedRouteBlock()`.
3. `processNextFrontPathItem` works out the **front**'s next path item (`nextFrontPathItem`): the first item of the path (`pathItem(from:direction:segmentIndex:)`) from the block the front is entering to the end of the segment, or at the end of a segment (front item's `toBlock` is `frontItemEndBlock`) the first item of the next segment from where it starts (the route's start block for the first, otherwise the block the previous segment actually ended in) in its `direction`. It sets the direction (reversing at a segment start if needed), then `reserveOrRun`: reserve the next block/points/locks; if blocked → `stoppingForResource` (or, if the train is stationary and may already be at or past its end of block sensor — at the route start, or stopped at a segment end at the sensor that is the block's end in the direction it now leaves — stop and `stoppedForResource` until the resource is freed), else set points and `running`. The train is not given a speed at the route start until the first item is reserved. Each item the front moves on to is also queued in `rearItems`; the rear is on the first, which is removed when the rear clears it.
   The path keeps clear of other trains where it can: it is searched with `LayoutTrackSnapshot.isBlocked(_:for:)`, which rules out a block route whose `toBlock` another train holds (reserved/occupied/vacating) or has locked for the opposite direction, or whose points another train has reserved. If no such path exists to the segment's `toBlock`, the first of its alternative end blocks (`Layout.alternativeEndBlocks`) with a clear path is used instead, skipping any the next segment has no nominal path from, or whose nominal path from it passes back through the block being left or the named end block (the train would go round to where it started); `frontItemEndBlock` records the block chosen, which is where the segment ends, the train stops and the next segment starts. The choice is made again with each path item, so it is fixed only when the front enters the end block. If there is no clear path to any of them, the shortest path to `toBlock` is taken and the train waits for the resource as usual. Taking a path other than the shortest, or an alternative end block, is logged at info level. `reservePathItem` stays the final check.
4. **Sensor events** (`handleSensorSet`, which passes them to `handleFrontSensor` or `handleRearSensor`), classified by front/rear (from the DCC direction) and start/end of block (from the travel direction in the sensor's block, read from its block state, falling back to the train's direction if the block is not held by the train):
   - front at start of `toBlock` → block occupied, previous vacating, advance;
   - front inside `toBlock` → `checkForTrainStop` (timer stop, or `endRoute` if `.ending`). A `.single` sensor is both start and end, so the front gets both steps in order (occupy/advance, then `checkForTrainStop`); for a stop-on-entry segment the front at a `.single` sensor is ignored and the rear stops the train;
   - a segment that reverses the train into a block it still holds (straddling it, e.g. stopped at a `.single` sensor, which can't show the rear leaving): `processNextFrontPathItem` sets the block back to `.occupied` and drops the `rearItems` entry that would vacate it, and `reservePathItem` accepts a `toBlock` held by the same train without re-reserving it;
   - front at end of `fromBlock` while still waiting → stop (`stoppedForResource`/`stoppedAtSensor`) or mark vacating;
   - rear at start of `toBlock` of the first of `rearItems` → its `fromBlock` vacant, direction lock released, item removed. `endRoute` clears `rearItems` after freeing the blocks, and `processVacatedBlock` only moves the rear on if the block is already vacant, so a rear event after the route ends (a short train, or both ends tripping a `.single` sensor) doesn't free a block twice.
5. `didFreeResource` → every operator waiting on that resource works its next path item out again (nothing was reserved for it, so it may now take a different path) and retries (`resumeWithPathItem`).
6. Speed (`setTrainSpeed`) is derived from train state, block exit and the end signal aspect (exit and end signal for the train's travel direction in that block) (stop→slow, diverging→normal, distant stop→normal, else fast; no signal at the exit→normal). `lastCommandedTrainSpeed` tracks the last speed sent; `stopTrain()` resets it to `.stop`, so the next calculation always re-sends a speed. If a retry after a freed resource is still blocked, `resumeWithPathItem` stops the train and returns without touching speed or route state; if it succeeds it sets the route state to active.
7. Stops: the path item reaching the end of a segment with a `waitTime` stops at the block's station sensor (delay = half train length / speed) or its end sensor. With `stopAt: .entered` the stop sensor is the block's start sensor in the direction of travel, matched only when the **rear** sets it (`isStoppingOnEntry`; other front sensors in the block are ignored, except the end sensor, which stops a train longer than the block with a warning). Stopped there, the start sensor is the block's end after a reversal, so a blocked train stays `stoppedForResource`. A sensor can pulse more than once as a train passes, so for each front item the arrival in the block to stop in (`hasBegunStopArrival`) and the stop itself (`hasBegunStop`, covering both the timer stop and `endRoute`) happen only once; both are cleared when the front moves on. Last segment → `.ending` → `endRoute`: stop, idle, free all other blocks held by the train (the train is idle in the stop sensor's block), wait, light off, release session, `.ended`, publish `didEndRoute`.
8. When no operators are active, `LayoutManager` schedules a **dormant** shutdown after 10 s (cancelled if a route starts): stop trains, signals off.

## 6. Signalling (`SignalCoordinator` / `SignalTrackState`)
- Each signal finds its **next monitored block** following its indication and current point positions (points against → stop), together with the travel direction in it of a train passing the signal (derived with `Block.entryDirection(through:)`; equal to the signal's direction except across a loop closure). Unmonitored blocks are passed through in their own travel direction.
- Home aspect `go` only if the signal block is vacant/occupied in the signal's direction and the next block is vacant or reserved for the same train; otherwise `stop`.
- A train stopping or stopped for a resource (`stoppingForResource`/`stoppedForResource`) holds the home aspect of the end signal of its waiting path item's `fromBlock`, in the item's `fromDirection`, at `stop`, even if the points happen to lead to a vacant block (`LayoutTrackSnapshot.isTrainWaitingForResource`). It is read from the train state, so it clears as soon as the train runs or goes idle. `reserveOrRun` therefore sets the train running before it sets the speed, which reads this signal.
- `go` becomes `left/right` if the first point on the route is set to diverge (uses `branchOrientation`).
- Distant aspect = home aspect of the signal in the next block for the direction a train passing this signal travels in that block. If there is no such signal (siding, buffer stop), the distant shows caution (`stop`). The distant is only set while the home aspect is `go` (or a diverging aspect); otherwise it is `off`. `SignalCoordinator.refresh` works every green signal's final home aspect (diverging direction) out first and only then the distant aspects, so a distant never repeats a next signal's home aspect before its diverging direction is applied (the result would depend on dictionary order).
- Only changed signals are sent to hardware (CBUS ASON2 with home+distant bytes) and MQTT.

## 7. Hardware / external interfaces
- **CBUS** over CANUSB4 (auto-discovered by USB VID 0x04D8 / PID 0xF80C on macOS via IOKit, Linux via sysfs), 115200 baud, ASCII GridConnect frames `:S6FC0N<op><data>;`.
  - Out: DSPD (speed), DFNON/DFNOF (functions), RLOC/GLOC/KLOC/DKEEP (sessions), STOP, ARST, RDCC3 (DCC accessory packet for points), ASON2/ASOF (signals).
  - In: ASON1/ASOF1 (sensor set/unset with orientation), PLOC, ERR, STAT, ASOF3 (sensor statistics).
- **MQTT** topics: `railway/state` (JSON `LayoutItemState`; a train's also carries `currentBlock`, the block it was last known to be in, omitted when unknown), `railway/topology` (published retained at startup so a viewer such as RailState that connects later still receives it: `layoutName` (the layout class, e.g. `Final26v4`); `blockTopologies`, keyed by block id, with `forwardEndSignal`, `reverseEndSignal`, `length` (cm) and `forwardExit`/`reverseExit`; `signalLocations`; `points`, the point ids; `pointTopologies`, keyed by point id, with `branchOrientation` (`left`/`right`), `defaultPosition` and the `single`/`straight`/`branch` legs. An exit or leg is `{block}` or `{point, leg}` (leg `Single`/`Straight`/`Branch`, as in point state), and an optional field is omitted when not set: a missing exit means the track ends there. Together these give the whole track graph, each block end joined to a block or a point leg), `railway/trains` (the train roster as a JSON array of `TrainInfo` `{id, name, address, length}`, also published retained at startup), `railway/route` (incoming `RouteParams`), `railway/result` (one reply per route request: JSON `RouteResult` `{success, routeID, trainID, message}`, message empty on success; sent by `sendRouteSuccess` / `sendRouteError`). Default broker `192.168.68.52:1883` (env `MQTT_HOST`/`MQTT_PORT` or CLI).
- **Console** (macOS): `sn<id>` / `ss<id>` simulate a north/south pulse on the sensor with that logical id (not its hardware address) followed 2s later by a pulse in the other orientation, `x` = shutdown (button 3), `st` = print status, `dp` = write every block route and every block-to-block path (both directions) to a timestamped file in the home directory (`Layout.topologyDump()`), for diffing topology changes, `tb <train> <block>` = place an idle train in a block (`placeTrain`, e.g. after moving it by hand; a refusal is logged), `rr <toBlock> <f|r> [train] [e]` = run a single-segment test route from the train's current block in the given block direction (route id 1, train id defaults to 1, `halt` wait at the end, a trailing `e` stopping as soon as the train is wholly in the block; a rejected route is logged).
- **Route script**: `scripts/run-route <train> <block:f|r[:wait[:end|entered]]> ...` (Python, uses the `mosquitto_rr` client) publishes a run route request to `railway/route` and prints the reply from `railway/result`; exit status 0 accepted, 1 rejected, 2 no usable reply. `--dry-run` prints the JSON, `--host`/`--port` (or `MQTT_HOST`/`MQTT_PORT`) choose the broker.
- **Service** (Raspberry Pi): `deploy/RailwayManager@.service` is a `systemd` template whose instance name is the layout (`systemctl start RailwayManager@window`). It runs `~train/RailwayManager/.build/debug/RailwayManager -layout <name>` with CBUS and MQTT and no routine; `flock` allows only one instance, and it is not restarted automatically. `systemctl stop` sends SIGTERM, which the app does not handle, so it exits without stopping trains; the MQTT end-manager request stops them and exits cleanly.
- **LEDs**: blue = dormant, green = running (slow flash = ending), red = error. No-op on macOS; elsewhere driven via `CBUSManager.setLED` (currently an empty stub).

## 8. Error handling
- `TrainError` cases each flagged `isFatal`, with a readable `description` used in logs and error messages. In `runManager` a fatal error sets layout `.error` and `fatalError`s; route requests from MQTT that fail are logged and skipped. Every route request (run route, stop all trains, end manager) gets one reply on `railway/result`: success with an empty message, or failure with the error text, plus the route and train IDs (a publish failure is only logged).
- A sensor set in a block with no train, while the layout is not `.dormant` or `.error`, puts the layout into `.error` (red LED) and stops all trains (`LayoutManager.sensorSet`). In `.dormant`/`.error` it is only logged as a failed event.
- A `TrainError.applicationError` inside `processEvent` also puts the layout into `.error` (stopping all trains); other errors only trigger the emergency stop below.
- Any error inside `processEvent` triggers a CBUS emergency stop. If that fails (CBUS unreachable) the error is logged and the layout enters `.error` (red LED, individual stops attempted) instead of crashing.
- Delayed speed commands are held per DCC session in `CBUSManager.pendingSpeedCommands`. Any newer speed/stop for the session, a session release, or an emergency stop cancels the pending one, so a delayed speed can never override a later stop.
- Telemetry failures are swallowed (`try?`) so they never fail a state change.

## 9. Known issues, loose ends & risks (candidates for future changes)

**Likely bugs**
- None currently known.

**Limitations**
- A block with only a `.single` sensor can't show the rear leaving it: the block stays vacating until the rear trips a sensor in the next block.

**Incomplete / TODO**
- The loop-length check (section 11) uses each segment's nominal path; a path taken at runtime to avoid other trains is not checked.
- Path avoidance looks only at the blocks and points on each block route, not the contiguous blocks beyond (which `reservePathItem` checks), and at blocks held by other trains anywhere ahead, so a train standing far ahead can cause a detour; the path is worked out again at every block, so the train returns to the shortest path once it is clear. A waiting train only looks for a new path when the resource it is waiting for is freed, or, when waiting to enter its segment's end block, when one of the blocks the segment can end in is freed (`handleFreedResource`).
- Speed-change delay should depend on block length.
- Loops are not reserved as a unit: a second train can take a loop's exit block while the first is in the loop, and neither can then move (section 11, loop reservation step 3).
- The `waiting` train state is never set; `didEndTimer`, buttons 1 and 5 unused.
- Lights (`Light`, `Block.associatedLights`, `CBUSManager.setLight/setClocks/setLED`) are stubs.
- All signals in `Final26v4` have address 0 (not wired yet), and it has no block lengths, so `checkLoopLengths` can't check it.

**Dead / legacy code**
- `RailwayHardware.swift` (commented-out protocol), `CBUSHardwarePoint`, `CBUSManager.setPoint/resetPoint/setSignal(_:state:)`, `SignalCoordinator` instance (only statics used), `LayoutEvent.isRouteEvent/didChangeSignals`, `LayoutEventType`, `Queue`, async Sequence helpers, `PathItem.initialPathItemForBlock`, `TrainError.noLockToRelease` (never thrown), `TestTrack2`, `TramSplit`, SunCalc dependency.
- `.swiftpm/xcode/ModelRailwayHardware/` held an older standalone copy of the hardware package, since merged into `Sources/ModelRailwayHardware/`. The folder is now empty, but the repo still tracks it as a submodule gitlink (mode 160000) with no `.gitmodules` entry, so `git submodule` commands fail. `git rm --cached .swiftpm/xcode/ModelRailwayHardware` removes the orphan entry.

**Design observations**
- Layouts are compiled in (`Final26v4` etc.); moving them to JSON/MQTT config, as for the train roster, would allow changes without rebuilds.
- No unit tests; the topology/path/signal logic is pure and would be easy to test with `TestTrack2`/`TramSplit`.
- Signals are both polled (0.2 s) and force-refreshed on every `signalState()` read.
- Stop timing uses `Task.sleep` inside `RouteOperator` (`checkForTrainStop`, `endRoute`; there is a TODO to replace this with a stop event). The actor stays reentrant during the sleep, so other events for the same train can be processed while it waits.
- When a block is freed, its associated points are released one at a time with a 200 ms gap, so they don't all switch at once and risk a short.

## 10. How to extend (quick guide)
- **New layout**: subclass `Layout`, fill `blocks`, `points` (+ `setConnection`), block exits (`setExit`), `signals`, `sensors`, optionally `initialTrainBlocks` and `alternativeEndBlocks`, then call `buildLayout()`; add a case to `LayoutName` in `RailwayManager.swift` and select it with `-layout <name>`. Run to check `layoutIsValid()`.
- **New train**: add an entry to the trains file (`~/.railwaymanager/trains.json`, or `Resources/trains.json` for the built-in roster, which needs a rebuild); see Roster in section 4.
- **New event**: add a case to `LayoutEvent` (+ `description`, `isRouteEvent`), publish via `LayoutEventHub.shared.publish`, handle in `LayoutManager.processEvent`.
- **New CBUS message**: add op code in `CBUSOpCodes.swift`, encoding in `CBUSManager.sendCBUSMessage`, decoding in `processReceivedMessage`.
- **New MQTT command**: extend `RouteParams.RouteCommand` and the switch in `RailwayManager.monitorRouteRequests`.

## 11. Reversing loop support

### Problem
Route finding and train control originally assumed one layout-wide meaning of "direction": `Layout.path()` searched a forward graph or a reverse graph, and commanding a train DCC-forward was assumed to move it forward in every block. A reversing loop breaks this: a train running DCC-forward goes out of a block in one direction and comes back through it in the other, so no single layout-wide orientation exists.

### Design: three separate directions
| Concept | Meaning | Changes when |
|---|---|---|
| **Travel direction in a block** (`BlockDirection`) | Which end of *that* block the train is heading for | Crossing a connection that flips orientation (the loop closure) |
| **DCC direction** (`DCCDirection`) | Loco decoder forward/reverse | Only when the route reverses the train (segment boundary) |
| **Facing** (per train, a `BlockDirection`) | Block direction the loco travels in when commanded DCC forward | Flips each time the train crosses a flipping connection |

- DCC direction = forward if travel direction == facing, else reverse (`LayoutTrainController.dccDirection`).
- Front/rear sensor detection uses the DCC direction (sensor magnets are fixed to the train).
- Block orientation is already local in the layout data: sensor start/end, signal directions and block exits are all relative to each block. A flip can be **derived** from existing definitions — entering block B through the connection listed as B's `forward` exit means travelling `reverse` in B; for a direct block→block link, check which of Y's exits points back to X. No new layout data is needed, and layouts without loops (Cellar) have no flips.

### Done
The steps below are a record. The `Cellar`, `TestLoop` and `Xmas26` layouts they mention were removed in October 2026; `TestLoop2` (the same loop with two stubs S1/S2) is now the reversing-loop test layout.

1. `Direction` renamed to `BlockDirection` (commit `6b087e5`, case names kept so layouts and MQTT JSON are unchanged).
2. `DCCDirection` added for the hardware layer, with `dccDirection(_:)` as the single conversion point (commit `621acea`).
3. Per-train facing (`trainFacing`, `facing(_:)`, `setTrainFacing`), defaulting to forward. Nothing changes facing yet.
4a. Topology dump: console `dp` writes `Layout.topologyDump()` (sorted block routes, and the path or "no route" for every block pair in both directions) to `~/RailwayManager-topology-<Layout>-<timestamp>.txt`. A Cellar baseline taken before step 4 is diffed after each topology sub-step.
4b. `BlockRoute.toDirection` (entry direction into the next block); `traversePointChain` also returns the point leg that connects to the block; `layoutIsValid()` requires links to be matched by the receiving block's exits.
4c. Single `layoutGraph` of block/direction vertices replaces the forward/reverse graphs; `path()` searches to the target block in either direction; `PathItem` has `fromDirection`/`toDirection`. Nothing reads the path item directions yet. `layoutIsValid()` logs success at info level.
4d. `contiguousBlocks()` returns (block, direction) pairs, following direction changes across block→block links and stopping if a block repeats.
5a. Direction locks store (train, direction) per block (`DirectionLock`) and are checked against the travel direction in each block; `reservePathItem` starts from the path item's `toDirection` and ignores the reserving train's own locks. Only differs from before if a train reverses while still holding locks ahead of it: those locks keep their original direction, where previously they took the train's new direction.
5b. `BlockRuntimeState` carries the train's travel direction in each block, and `snapshot.travelDirection(in:)` reads it from there instead of the train's single direction (the snapshot no longer holds train directions). When a new segment reverses the train, `RouteOperator.processNextFrontPathItem` calls `reverseTravelDirection(of:)` to flip the direction in every block the train holds, matching the old behaviour where all its blocks followed the train's direction.
6. Signals: `Signal.nextBlock` returns (block, direction) and the next-block direction checks in `signalIndication`, the distant-signal lookup and the diverging-route walk through unmonitored blocks use it instead of the signal's direction. `entryDirection` moved from `Layout` to `Block` so signal code can use it. `layoutIsValid()` checks each signal's indication matches its block exit (all Cellar signals do).
7a. `RouteOperator.handleSensorSet` works out start/end of block from the travel direction in the sensor's block (its block state) instead of the train's direction.
7b. `RouteOperator.travelDirection(in:)` (block state direction, falling back to the train's direction) is used by `handleSensorSet` and by `setTrainSpeed` for the block-exit check and end-signal lookup; the stop sensor (end sensor when there is no station sensor) is chosen with the path item's `toDirection`.
7c. Facing: `LayoutTrainController.crossOrientationChange` flips the train's direction and facing together when the front enters a block across a loop closure. `processNextFrontPathItem` detects a reversal by comparing the next path item's `fromDirection` with the train's direction (rather than the segment's starting direction), so a loop closure part-way through a segment is not mistaken for a reversal. No effect on Cellar (no loop closures).
8a. `TestLoop` layout (S stub, A approach, point 1, loop B→C returning via the branch into A) and the `-layout` option (`LayoutName`, default Cellar).
8b. Built-in `TestLoop` route (`TestLoop Routes.swift`): S→C forward (through the branch, so the train crosses the loop closure and enters C travelling reverse), halt, then C→S reverse via B and A. DCC stays forward throughout; the train ends in S facing the other way. Console sequence with a short train (front = `sn`, rear = `ss` while DCC forward): `sn2 sn3 ss3 sn4 sn8 ss8 sn7`, wait for the halt, then `sn6 ss6 sn5 sn4 ss4 sn3 sn2 ss2 sn1`.

The Cellar topology dump was identical to the baseline after 4b and 4c (it does not cover `contiguousBlocks()`).

### Remaining steps
None: all steps are done and the TestLoop route runs correctly with the console sensor sequence (along with the Cellar route). Open items are under *Loop-specific considerations*.

### Loop-specific considerations
- Initial facing: a route can set it with `initialDCCDirection` (in `Route` and the MQTT route JSON). Without it the train keeps its facing from the previous route, or forward if it has not run. Not persisted across restarts.
- Track polarity: none needed with an auto-reverser; if a relay is used, model it as a resource set with the path item, switched only while the train is wholly inside the loop.
- **Loop reservation.** Within a stretch of a route with no reversal (`Route.blockStretches(from:in:)`, from each segment's nominal path), a block the front enters twice marks a loop (or a full circuit). Two problems: (a) a train longer than the loop comes back to the block while its own rear is still there and stops waiting for itself; (b) another train can take the exit block (e.g. S→A on TestLoop) while the first is in the loop, so neither can move.
  1. *Done:* `Block.length` (optional, cm) and `Route.checkLoopLengths(for:from:in:)`, called by `LayoutManager.runRoute`: the blocks between the two visits must total at least the train's length, otherwise the route is rejected (`invalidRoute`); if any length is unknown it logs a warning and skips the check. Fixes (a). TestLoop2 has lengths (loop B + C = 120 cm); Final26 has none. The check uses whole block lengths, so sensor gaps near block ends leave slightly less room than it allows.
  2. *Not needed:* letting a train re-reserve a point it already holds. A point is released when the block it was reserved from is freed, i.e. when the rear clears it, so while the train still holds the junction point its rear is on or over it and re-setting the point would be unsafe. With (1) the train fits, so by the time its front reaches the end of the loop block its rear has cleared the junction and the point is free; a long train may slow briefly in the last loop block.
  3. *Future (not yet fixed):* reserve the loop as a unit. When a train is about to enter a loop, reserve every block from the entry to the block after the exit (C, B and A in the exit direction on TestLoop2) atomically in the reservation critical section, and stop before the loop if any is unavailable; a block the rear vacates that the train needs again (A) stays reserved for it instead of becoming vacant. Needs multi-item reservation in `LayoutTrackStateService` and a change to `processVacatedBlock`. Fixes (b). Test with two trains on TestLoop2 over MQTT: the second should wait in S1/S2 until the first has left the loop.
