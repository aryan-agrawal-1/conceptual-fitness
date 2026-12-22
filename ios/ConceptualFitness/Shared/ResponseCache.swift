import CryptoKit
import Foundation

@MainActor
final class ResponseCache {
    static let shared = ResponseCache()

    private final class Entry {
        let data: Data
        var decoded: Any?

        init(data: Data, decoded: Any? = nil) {
            self.data = data
            self.decoded = decoded
        }
    }

    private static let maximumFileCount = 240
    private let memory = NSCache<NSString, Entry>()
    private let directory: URL
    private let diskQueue = DispatchQueue(label: "ConceptualFitness.ResponseCache", qos: .utility)

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Responses", isDirectory: true)
        memory.countLimit = 120
        let root = self.directory
        diskQueue.async { Self.removeOldestFiles(in: root) }
    }

    func value<Value: Decodable>(for path: String, userID: String, decoder: JSONDecoder = JSONDecoder()) -> Value? {
        let key = Self.key(path: path, userID: userID)
        let entry: Entry
        if let remembered = memory.object(forKey: key as NSString) {
            entry = remembered
        } else if let data = try? Data(contentsOf: directory.appendingPathComponent(key)) {
            entry = Entry(data: data)
            memory.setObject(entry, forKey: key as NSString)
        } else {
            return nil
        }
        if let decoded = entry.decoded as? Value { return decoded }
        guard let decoded = try? decoder.decode(Value.self, from: entry.data) else { return nil }
        entry.decoded = decoded
        return decoded
    }

    func store<Value: Decodable>(_ data: Data, decoded: Value, for path: String, userID: String) {
        let key = Self.key(path: path, userID: userID)
        let previous = memory.object(forKey: key as NSString)
        memory.setObject(Entry(data: data, decoded: decoded), forKey: key as NSString)
        guard previous?.data != data else { return }
        let root = directory
        diskQueue.async {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? data.write(to: root.appendingPathComponent(key), options: [.atomic, .completeFileProtection])
        }
    }

    func remove(_ path: String, userID: String) {
        let key = Self.key(path: path, userID: userID)
        memory.removeObject(forKey: key as NSString)
        let file = directory.appendingPathComponent(key)
        diskQueue.sync { try? FileManager.default.removeItem(at: file) }
    }

    func removeAll() {
        memory.removeAllObjects()
        let root = directory
        diskQueue.sync { try? FileManager.default.removeItem(at: root) }
    }

    private static func key(path: String, userID: String) -> String {
        SHA256.hash(data: Data("\(userID) \(path)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func removeOldestFiles(in directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        guard files.count > maximumFileCount else { return }
        let modified = { (file: URL) in
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        for file in files.sorted(by: { modified($0) < modified($1) }).prefix(files.count - maximumFileCount) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
