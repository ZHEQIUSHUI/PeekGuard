import Foundation
import Combine

// MARK: - 路径

enum Paths {
    static let root: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PeekGuard", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static var config: URL { root.appendingPathComponent("config.json") }
    static var people: URL { root.appendingPathComponent("people.json") }
    static var stats: URL { root.appendingPathComponent("stats.json") }
    static let faces: URL = dir("faces")
    static let records: URL = dir("records")

    private static func dir(_ name: String) -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

// MARK: - 配置

enum UnknownPolicy: String, Codable, CaseIterable { case trigger, ignore }
enum CoverStyle: String, Codable, CaseIterable { case blur, solid }
enum OfficeMatch: String, Codable, CaseIterable { case any, all }

struct OfficeNetwork: Codable, Hashable, Identifiable {
    var id = UUID()
    var label: String
    var gatewayIP: String
    var gatewayMAC: String
    var ssid: String?
}

struct Config: Codable {
    var enabled = true
    var pauseUntil: Date?

    // 节奏
    var intervalSec: Double = 3
    var fastIntervalSec: Double = 1
    var confirmHits = 2
    var restoreAfterClear = 3
    var hd = true

    // 本人判定（人脸框高度占画面高度的比例）
    var selfMinHeight: Double = 0.20
    var selfMaxHeight: Double = 0.95
    var selfMaxCenterOffset: Double = 0.30

    // 其他人
    var maxYawDeg: Double = 30
    var maxPitchDeg: Double = 30
    var minOtherHeight: Double = 0.07
    var matchThreshold: Double = 0.38
    var unknownPolicy: UnknownPolicy = .trigger
    var recordObservations = true

    // 动作
    var actLock = false
    var hideBundleIDs: [String] = []
    var coverBundleIDs: [String] = []
    var coverStyle: CoverStyle = .blur
    var coverTint: Double = 0.35

    // 办公室
    var officeEnabled = false
    var officeMatch: OfficeMatch = .any
    var geoEnabled = false
    var geoLat: Double?
    var geoLon: Double?
    var geoRadius: Double = 200
    var netEnabled = true
    var networks: [OfficeNetwork] = []

    // 记录
    var keepDays = 14

    /// 读盘时用默认值补齐新增字段，旧配置不会因为缺字段读失败。
    static func load() -> Config {
        let def = Config()
        guard let d = try? Data(contentsOf: Paths.config),
              let saved = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let defData = try? JSONEncoder().encode(def),
              var base = try? JSONSerialization.jsonObject(with: defData) as? [String: Any]
        else { return def }
        for (k, v) in saved { base[k] = v }
        if let merged = try? JSONSerialization.data(withJSONObject: base),
           let c = try? JSONDecoder().decode(Config.self, from: merged) { return c }
        return def
    }
}

// MARK: - 人员

enum Role: String, Codable, CaseIterable { case trigger, ignore }

struct Sample: Codable, Identifiable, Hashable {
    var id = UUID()
    var emb: [Float]
    var thumb: String          // faces/ 下的文件名
    var added = Date()
}

struct Person: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var role: Role
    var isOwner = false
    var samples: [Sample] = []
}

// MARK: - 记录

struct FaceRecord: Codable, Identifiable, Hashable {
    var id = UUID()
    var crop: String           // 记录目录下的文件名
    var emb: [Float]?
    var personID: UUID?
    var name: String
    var cls: String
    var sim: Float
    var yaw: Double?
    var pitch: Double?
}

struct Record: Codable, Identifiable, Hashable {
    var id = UUID()
    var time = Date()
    var kind: String           // trigger / observe
    var actions: [String]
    var image: String
    var faces: [FaceRecord]
    var dir: URL { Paths.records.appendingPathComponent(id.uuidString, isDirectory: true) }
}

// MARK: - 统计

struct DayStats: Codable {
    var checks = 0
    var cameraSec = 0.0
    var analyzeMs = 0.0
    var triggers = 0
    var cpuSec = 0.0
    var energyJ = 0.0
}

enum Day {
    static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()
    static var today: String { fmt.string(from: Date()) }
}

// MARK: - 全局状态

enum GuardState: String { case idle, suspect, triggered }

final class Store: ObservableObject {
    static let shared = Store()

    @Published var config: Config { didSet { scheduleSave() } }
    @Published var people: [Person] { didSet { savePeople() } }
    @Published var status = "启动中"
    @Published var guardState: GuardState = .idle
    @Published var debug: DebugSnapshot?
    @Published var debugLive = false
    @Published var records: [Record] = []
    @Published var stats: [String: DayStats] = [:]
    @Published var message = ""

    private var saveItem: DispatchWorkItem?

    init() {
        config = Config.load()
        if let d = try? Data(contentsOf: Paths.people),
           let p = try? JSONDecoder().decode([Person].self, from: d) {
            people = p
        } else {
            people = []
        }
        if let d = try? Data(contentsOf: Paths.stats),
           let s = try? JSONDecoder().decode([String: DayStats].self, from: d) {
            stats = s
        }
    }

    var owner: Person? { people.first { $0.isOwner } }
    var today: DayStats { stats[Day.today] ?? DayStats() }

    func updateToday(_ f: (inout DayStats) -> Void) {
        var s = stats[Day.today] ?? DayStats()
        f(&s)
        stats[Day.today] = s
    }

    private func scheduleSave() {
        saveItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.saveConfig() }
        saveItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    func saveConfig() {
        if let d = try? JSONEncoder().encode(config) { try? d.write(to: Paths.config, options: .atomic) }
    }

    func savePeople() {
        if let d = try? JSONEncoder().encode(people) { try? d.write(to: Paths.people, options: .atomic) }
    }

    func saveStats() {
        // 只留最近 60 天
        let keep = Set((0..<60).map { Day.fmt.string(from: Date().addingTimeInterval(Double(-$0) * 86400)) })
        stats = stats.filter { keep.contains($0.key) }
        if let d = try? JSONEncoder().encode(stats) { try? d.write(to: Paths.stats, options: .atomic) }
    }

    // MARK: 人员操作

    func addSample(to personID: UUID, emb: [Float], thumbPNG: Data?) {
        guard let i = people.firstIndex(where: { $0.id == personID }) else { return }
        var s = Sample(emb: emb, thumb: "")
        s.thumb = s.id.uuidString + ".png"
        if let thumbPNG { try? thumbPNG.write(to: Paths.faces.appendingPathComponent(s.thumb)) }
        people[i].samples.append(s)
    }

    @discardableResult
    func ensureOwner() -> UUID {
        if let o = owner { return o.id }
        let p = Person(name: "我", role: .ignore, isOwner: true)
        people.insert(p, at: 0)
        return p.id
    }

    func deletePerson(_ id: UUID) {
        guard let p = people.first(where: { $0.id == id }) else { return }
        for s in p.samples { try? FileManager.default.removeItem(at: Paths.faces.appendingPathComponent(s.thumb)) }
        people.removeAll { $0.id == id }
    }

    func deleteSample(person: UUID, sample: UUID) {
        guard let i = people.firstIndex(where: { $0.id == person }),
              let s = people[i].samples.first(where: { $0.id == sample }) else { return }
        try? FileManager.default.removeItem(at: Paths.faces.appendingPathComponent(s.thumb))
        people[i].samples.removeAll { $0.id == sample }
    }

    // MARK: 记录

    func reloadRecords() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: Paths.records, includingPropertiesForKeys: nil)) ?? []
        var out: [Record] = []
        for d in dirs {
            if let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
               let r = try? JSONDecoder().decode(Record.self, from: data) { out.append(r) }
        }
        records = out.sorted { $0.time > $1.time }
    }

    func saveRecordMeta(_ r: Record) {
        if let d = try? JSONEncoder().encode(r) {
            try? d.write(to: r.dir.appendingPathComponent("meta.json"), options: .atomic)
        }
        if let i = records.firstIndex(where: { $0.id == r.id }) { records[i] = r }
    }

    func deleteRecord(_ r: Record) {
        try? FileManager.default.removeItem(at: r.dir)
        records.removeAll { $0.id == r.id }
    }

    func purgeOldRecords() {
        let limit = Date().addingTimeInterval(-Double(max(1, config.keepDays)) * 86400)
        let fm = FileManager.default
        for d in (try? fm.contentsOfDirectory(at: Paths.records, includingPropertiesForKeys: nil)) ?? [] {
            if let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
               let r = try? JSONDecoder().decode(Record.self, from: data) {
                if r.time < limit { try? fm.removeItem(at: d) }
            } else {
                try? fm.removeItem(at: d)
            }
        }
    }
}
