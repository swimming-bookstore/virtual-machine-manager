import Foundation

// MARK: - Data Transfer Models

struct SqliteDatabaseDTO: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var label: String?
    var restorePath: String?
    var sqliteCommand: String?
    var sqliteRestoreCommand: String?

    var id: String { "\(name)::\(path)" }

    enum CodingKeys: String, CodingKey {
        case name, path, label
        case restorePath = "restore_path"
        case sqliteCommand = "sqlite_command"
        case sqliteRestoreCommand = "sqlite_restore_command"
    }

    init(
        name: String,
        path: String,
        label: String? = nil,
        restorePath: String? = nil,
        sqliteCommand: String? = nil,
        sqliteRestoreCommand: String? = nil
    ) {
        self.name = name
        self.path = path
        self.label = label
        self.restorePath = restorePath
        self.sqliteCommand = sqliteCommand
        self.sqliteRestoreCommand = sqliteRestoreCommand
    }
}

struct BackupConfigDTO: Codable, Equatable {
    var app: String?
    var paths: [String]
    var keep: Int
    var destination: String?
    var patterns: [String] = []
    var excludePatterns: [String] = []
    var excludeCaches: Bool = false
    var excludeIfPresent: [String] = []
    var keepExcludeTags: Bool = false
    var sqliteDatabases: [SqliteDatabaseDTO] = []
    var configExists: Bool = false
    var configSource: String = "uninitialized"

    enum CodingKeys: String, CodingKey {
        case app, paths, keep, destination, patterns
        case excludePatterns = "exclude_patterns"
        case excludeCaches = "exclude_caches"
        case excludeIfPresent = "exclude_if_present"
        case keepExcludeTags = "keep_exclude_tags"
        case sqliteDatabases = "sqlite_databases"
        case configExists
        case configSource
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        paths = try c.decodeIfPresent([String].self, forKey: .paths) ?? []
        keep = try c.decodeIfPresent(Int.self, forKey: .keep) ?? 10
        destination = try c.decodeIfPresent(String.self, forKey: .destination)
        patterns = try c.decodeIfPresent([String].self, forKey: .patterns) ?? []
        excludePatterns = try c.decodeIfPresent([String].self, forKey: .excludePatterns) ?? []
        excludeCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeCaches) ?? false
        excludeIfPresent = try c.decodeIfPresent([String].self, forKey: .excludeIfPresent) ?? []
        keepExcludeTags = try c.decodeIfPresent(Bool.self, forKey: .keepExcludeTags) ?? false
        sqliteDatabases = try c.decodeIfPresent([SqliteDatabaseDTO].self, forKey: .sqliteDatabases) ?? []
        configExists = try c.decodeIfPresent(Bool.self, forKey: .configExists) ?? false
        configSource = try c.decodeIfPresent(String.self, forKey: .configSource) ?? "uninitialized"
    }
}

struct BackupSnapshotDTO: Codable, Equatable, Identifiable {
    let id: String
    let vm: String
    let app: String?
    let createdAtEpochSec: UInt64
    let paths: [String]
    let archive: String
    let bytes: UInt64
    let sha256: String
    let note: String?
    let fileCount: Int?
    let sqliteCount: Int?
    let durationMs: UInt64?
    let format: String?
    let logicalBytes: UInt64?
    let addedBytes: UInt64?
    let reusedFiles: Int?
    let changedFiles: Int?
}

struct BackupToolVersionsDTO: Codable, Equatable {
    let borg: String?
    let borgLatest: String?
    let borgmatic: String?
    let borgmaticLatest: String?
}

struct BackupStateDTO: Codable, Equatable {
    let vm: String?
    let configPath: String?
    let repoPath: String?
    let repoBytes: UInt64?
    let toolVersions: BackupToolVersionsDTO?
    var config: BackupConfigDTO
    let snapshots: [BackupSnapshotDTO]
    let pathKinds: [String: String]?
}

struct BrowseMountDTO: Codable, Equatable {
    let mountPath: String
    let initialPath: String
    let online: Bool
}

struct BackupWorkerEventDTO: Decodable {
    let reqId: UInt64
    let op: String
    let ok: Bool
    let error: String?
    let state: BackupStateDTO?
    let manifest: BackupSnapshotDTO?
    let mount: BrowseMountDTO?
    let backupId: String?
    let tool: String?
    let toolVersions: BackupToolVersionsDTO?
}

