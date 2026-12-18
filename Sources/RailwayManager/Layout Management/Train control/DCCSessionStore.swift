import Foundation

enum DCCItemState: Equatable {
    case active(session: Int)
    case awaitingSession        // RLOC sent, waiting for PLOC
    case stealing               // The address was taken (ERR 2) and GLOC (steal) sent, waiting for PLOC
    case dormant                // No session: released, refused or cancelled
    
    var activeSession: Int? {
        switch self {
        case .active(let session):  return session
        default:                    return nil
        }
    }
}

actor DCCSessionStore {
    private var sessionState: [Train: DCCItemState] = [:]

    func setAwaiting(_ train: Train) {
        sessionState[train] = .awaitingSession
    }

    func setStealing(_ train: Train) {
        sessionState[train] = .stealing
    }

    func setActive(_ train: Train, session: Int) {
        sessionState[train] = .active(session: session)
    }

    func setDormant(_ train: Train) {
        sessionState[train] = .dormant
    }

    func session(for train: Train) -> Int? {
        sessionState[train]?.activeSession
    }

    func state(for train: Train) -> DCCItemState? {
        sessionState[train]
    }

    // The train waiting for a session (RLOC or GLOC sent) on the address, if any. Anything else on the
    // bus for that address (another cab's PLOC or ERR) is not ours to act on
    func pendingTrain(forAddress address: Int) -> Train? {
        sessionState.first(where: {
            guard $0.key.address == address else { return false }
            switch $0.value {
            case .awaitingSession, .stealing:   return true
            default:                            return false
            }
        })?.key
    }

    // The train holding the session
    func train(forSession session: Int) -> Train? {
        sessionState.first(where: { $0.value.activeSession == session })?.key
    }

    func activeSessions() -> [Int] {
        sessionState.values.compactMap(\.activeSession)
    }
    
    func activeTrains() -> [Train] {
        sessionState
            .filter({
            switch $0.value {
            case .active:   true
            default:        false
            }
            })
            .map(\.key)
    }
}
