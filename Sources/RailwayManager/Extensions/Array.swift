//
//  Array.swift
//  ModelRailway
//
//  Created by Phil Diggens on 25/03/2025.
//

import Foundation


extension Array {
    func item(at index: Int) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}

extension Array where Element: Hashable {
    var isUnique: Bool {
        var seen = Set<Element>()
        return allSatisfy { seen.insert($0).inserted }
    }
}
