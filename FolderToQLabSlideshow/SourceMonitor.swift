//
//  SourceMonitor.swift
//  FolderToQLabSlideshow
//
//  Created by Chad Sellers on 12/8/25.
//
import Foundation
import System
import CoreImage
import Cocoa
import CryptoKit

enum SortOrder: Int, CaseIterable {
    case creationDateOldestFirst = 0
    case creationDateNewestFirst = 1
    case modificationDateOldestFirst = 2
    case modificationDateNewestFirst = 3
    case alphabeticalAZ = 4
    case alphabeticalZA = 5

    var displayName: String {
        switch self {
        case .creationDateOldestFirst:     return "Creation Date (Oldest First)"
        case .creationDateNewestFirst:     return "Creation Date (Newest First)"
        case .modificationDateOldestFirst: return "Modification Date (Oldest First)"
        case .modificationDateNewestFirst: return "Modification Date (Newest First)"
        case .alphabeticalAZ:              return "Alphabetical (A-Z)"
        case .alphabeticalZA:              return "Alphabetical (Z-A)"
        }
    }
}

struct FileEntry {
    let path: String
    let creationDate: Date
    let modificationDate: Date
}

class SourceMonitor
{
    var sourceFolder = ""
    var client: OSCClient?
    var lastChange = Date(timeIntervalSince1970: 0)
    var lastFiles: Array<String> = []
    var lastHashes: Dictionary<String, SHA256.Digest> = [:]
    var updateQLabTimer: DispatchSourceTimer?
    var checkFilesTimer: DispatchSourceTimer?

    init()
    {
        signal(SIGUSR1, sigUSR1Handler)
        if let watchPath = UserDefaults.standard.url(forKey: "watchPath")
        {
            sourceFolder = FilePath(watchPath)!.string
        }
    }

    func monitorChanges()
    {
        checkFilesTimer?.cancel()
        checkFilesTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        checkFilesTimer?.schedule(deadline: .now(), repeating: .seconds(10), leeway: .milliseconds(100))
        checkFilesTimer?.setEventHandler {
            self.checkFiles()
        }
        checkFilesTimer?.resume()
    }

    func stop()
    {
        checkFilesTimer?.cancel()
        checkFilesTimer = nil
        client?.disconnect()
        client = nil
    }

    func checkFiles(forceUpdate: Bool = false, updateNow: Bool = false)
    {
        var changesPresent = forceUpdate
        if let theClient = client
        {
            if theClient.errorState
            {
                // Something went wrong before, so we should update
                changesPresent = true
                theClient.errorState = false
            }
        }
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: sourceFolder)
        {
            var currentEntries: Array<FileEntry> = []
            var currentHashes: Dictionary<String, SHA256.Digest> = [:]
            for file in files
            {
                var path: FilePath = FilePath(sourceFolder)
                path.append(file)
                if (isImage(path))
                {
                    var creationDate = Date(timeIntervalSince1970: 0)
                    var modificationDate = Date(timeIntervalSince1970: 0)
                    if let fileAttrs = try? fm.attributesOfItem(atPath: path.string)
                    {
                        if let thisDate = fileAttrs[.modificationDate] as? Date
                        {
                            modificationDate = thisDate
                            if thisDate > lastChange
                            {
                                changesPresent = true
                                lastChange = thisDate
                            }
                        }
                        if let thisDate = fileAttrs[.creationDate] as? Date
                        {
                            creationDate = thisDate
                            if thisDate > lastChange
                            {
                                changesPresent = true
                                lastChange = thisDate
                            }
                        }
                    }
                    currentEntries.append(FileEntry(path: path.string, creationDate: creationDate, modificationDate: modificationDate))
                    if let url = URL(filePath: path)
                    {
                        if let fileData = try? Data(contentsOf: url)
                        {
                            let fileHash = SHA256.hash(data: fileData)
                            currentHashes[file] = fileHash
                            if let lastHash = lastHashes[file]
                            {
                                if lastHash != fileHash
                                {
                                    changesPresent = true
                                }
                            }
                            else
                            {
                                changesPresent = true
                            }
                        }
                    }
                }
            }
            let sortOrder = SortOrder(rawValue: UserDefaults.standard.integer(forKey: "sortOrder")) ?? .creationDateOldestFirst
            switch sortOrder {
            case .creationDateOldestFirst:
                currentEntries.sort { $0.creationDate == $1.creationDate ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : $0.creationDate < $1.creationDate }
            case .creationDateNewestFirst:
                currentEntries.sort { $0.creationDate == $1.creationDate ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : $0.creationDate > $1.creationDate }
            case .modificationDateOldestFirst:
                currentEntries.sort { $0.modificationDate == $1.modificationDate ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : $0.modificationDate < $1.modificationDate }
            case .modificationDateNewestFirst:
                currentEntries.sort { $0.modificationDate == $1.modificationDate ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : $0.modificationDate > $1.modificationDate }
            case .alphabeticalAZ:
                currentEntries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            case .alphabeticalZA:
                currentEntries.sort { $0.path.localizedStandardCompare($1.path) == .orderedDescending }
            }
            let currentFiles = currentEntries.map { $0.path }
            if currentFiles != lastFiles
            {
                changesPresent = true
            }
            if changesPresent
            {
                lastFiles = currentFiles
                lastHashes = currentHashes
                updateQLabTimer?.cancel()
                if (updateNow)
                {
                    updateQLab(currentFiles)
                }
                else
                {
//                    print("Found changes. Trying in 32")
                    updateQLabTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
                    updateQLabTimer?.schedule(deadline: .now().advanced(by: .seconds(32)), repeating: .never, leeway: .milliseconds(100))
                    updateQLabTimer?.setEventHandler {
                        self.updateQLab(currentFiles)
                    }
                    updateQLabTimer?.resume()
                }
            }
        }
    }

    func isImage(_ path: FilePath) -> Bool
    {
        if let fileURL = URL(filePath: path)
        {
            if let _ = CIImage(contentsOf: fileURL)
            {
                return true
            }
        }
        return false
    }

    func updateQLab(_ files: Array<String>)
    {
        if client == nil
        {
            client = OSCClient()
        }
        let theClient = client!
        if !theClient.setSlideshowFiles(files)
        {
            // client is busy, try again
            lastChange = Date(timeIntervalSince1970: 0)
        }
    }
}

func sigUSR1Handler(signal: Int32)
{
    if let delegate = NSApp.delegate as? AppDelegate
    {
        delegate.monitor?.checkFiles(forceUpdate: true, updateNow: true)
    }
}
