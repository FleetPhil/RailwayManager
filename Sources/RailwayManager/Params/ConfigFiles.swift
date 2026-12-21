//
//  ConfigFiles.swift
//  RailwayManager
//
//  Where the editable JSON files (trains.json, routes-<layout>.json) are found.
//

import Foundation

enum ConfigFiles {
    // The RailwayManager project folder, found from this source file's location when the app was built,
    // so a binary built by Xcode (in DerivedData), swift build or on the Pi finds the files in the project.
    // A binary moved to another machine won't find it: give the files with -trains and -routes.
    static let directory: URL = URL(filePath: #filePath)
        .deletingLastPathComponent()    // Params
        .deletingLastPathComponent()    // RailwayManager
        .deletingLastPathComponent()    // Sources
        .deletingLastPathComponent()    // project folder

    // A file in the project folder
    static func url(_ name: String) -> URL {
        directory.appending(path: name)
    }

    // The file at path (~ allowed)
    static func url(path: String) -> URL {
        URL(filePath: NSString(string: path).expandingTildeInPath)
    }
}
