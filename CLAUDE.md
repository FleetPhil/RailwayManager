# RailwayManager — notes for Claude

Swift 6 command-line controller for Phil's model railway (the "Final26" layout, currently `Final26v4`): CBUS/DCC train, point and signal control, sensor handling, route running, MQTT telemetry and route requests.

**Read `ARCHITECTURE.md` first.** It describes the structure, runtime flow, known issues and, in section 11, the reversing-loop design, the steps taken and open loop-specific items.

## Working conventions
- Build is done by Phil in Xcode on his Mac; the code uses macOS-only APIs (IOKit) and hardware, so don't assume it can be built or run elsewhere. Make a change, let Phil build, then commit.
- Commit on `main`, author Phil Diggens <phil@diggens.com>. Don't push unless asked.
- Keep changes small, one step per commit, with no behaviour change unless that is the point of the change.
- For path-search changes that are not meant to change paths, the Final26v4 `dp` dump must stay identical.
- Keep `ARCHITECTURE.md` up to date with each change (known issues list, domain model, section 11 progress).
- Don't change the `BlockDirection` case names (`.forward`/`.reverse`); layout files and MQTT route JSON depend on them.

## Terminology
- `BlockDirection` – travel direction relative to a block's own orientation.
- `DCCDirection` – direction commanded to a loco decoder.
- Facing – per train, the block direction the loco travels in when DCC forward. `LayoutTrainController.dccDirection(_:)` is the only conversion between them (`setTrainFacing(_:dccDirection:travelling:)` is the inverse, for a route's `initialDCCDirection`).

## Testing without hardware
Run with `-noCBUS` (add `-noDCC` for routes over points with no DCC address, such as `Final26v4` points 1–13, which are otherwise rejected; and `-noMQTT` to not connect to MQTT, which starts nothing, so run test routes with `rr` or `-routine`). `-layout Final26v4` selects the Final26 layout (the default), `-layout TestLoop2` the reversing-loop test layout (no routines yet, so drive it with `rr` or MQTT) and `-layout window` the two-block layout. `-routine <name>:<trainID>` (repeatable, one per train) runs a layout's named routine (from its routes file: `-routes <path>`, default `~/.railwaymanager/routes-<layout>.json` if it exists, otherwise the built-in `Resources/routes-<layout>.json`; Final26v4 has `r4`, train 1 from J, and `allblocks`, train 1 from J through every block and back to check the sensors; window has `window`, train 3 from A) at startup, and `-test <routine>` (repeatable, concurrent) additionally starts a `TrainSimulator` for that routine's train, which emits the train's sensor events (front `n` / rear `s`) with delays, only while the train is moving, so a train held for a resource stays still until released. `-trains <path>` loads the train roster from a JSON file (default `~/.railwaymanager/trains.json` if it exists, otherwise the built-in `Resources/trains.json`). On macOS the console accepts `sn<id>` / `ss<id>` to simulate a north/south sensor pulse by sensor id, not hardware address (followed 2s later by the opposite pulse), `st` for status, `dp` to dump block routes and paths to a file in the home directory, `tb <train> <block>` to place an idle train in a block (trains start in the blocks given by their `initialBlocks` entry for the layout in the trains file), `ro <routine> [train]` to run a named routine of the layout's routes file with a train (default 1), `rr <toBlock> <f|r> [train] [e]` to run a single-segment test route from the train's current block (route id 1, train id defaults to 1, trailing `e` to stop as soon as the train is wholly in the block), `x` to shut down.
