//
//  AgentProjectStore.swift
//  Lorelei
//
//  Versioned local metadata for persistent Agents, Projects, and Project Sessions.
//

import Combine
import Foundation

struct AgentRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var title: String
    var instructions: String
    let createdAt: Date
    var updatedAt: Date
    let appearanceSeed: Int
    var isArchived: Bool
}

struct ProjectRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var directoryPath: String
    let createdAt: Date
    var updatedAt: Date
    var lastOpenedAt: Date
    var isArchived: Bool
}

struct ProjectSessionRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let agentID: UUID
    let projectID: UUID?
    var threadID: String?
    let createdAt: Date
    var updatedAt: Date
    var lastUsedAt: Date
}

struct AgentProjectSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var agents: [AgentRecord]
    var projects: [ProjectRecord]
    var sessions: [ProjectSessionRecord]
    var selectedAgentID: UUID
    var selectedProjectID: UUID?
}

enum AgentProjectStoreError: Error, Equatable, Sendable {
    case emptyName
    case emptyThreadID
    case duplicateProjectDirectory(String)
    case agentNotFound(UUID)
    case projectNotFound(UUID)
    case sessionNotFound(UUID)
    case noSelectedSession
    case cannotArchiveLastActiveAgent
    case writeFailed
    case corruptBackupFailed
}

nonisolated struct AgentProjectPersistence {
    var dataIfExists: (URL) throws -> Data?
    var persistAtomically: (Data, URL) throws -> Void
    var preserveCorruptOriginal: (URL) throws -> Void
    /// Keeps the file's bytes as loaded beside it, before Lorelei first
    /// replaces a snapshot it had to repair on load.
    var preserveOriginalBeforeRepair: (Data, URL) throws -> Void

    static let live = AgentProjectPersistence(
        dataIfExists: liveDataIfExists,
        persistAtomically: livePersistAtomically,
        preserveCorruptOriginal: livePreserveCorruptOriginal,
        preserveOriginalBeforeRepair: livePreserveOriginalBeforeRepair
    )

    static func memory() -> AgentProjectPersistence {
        let box = AgentProjectMemoryBox()
        return AgentProjectPersistence(
            dataIfExists: { _ in box.data },
            persistAtomically: { data, _ in box.data = data },
            preserveCorruptOriginal: { _ in },
            preserveOriginalBeforeRepair: { _, _ in }
        )
    }

    private static func liveDataIfExists(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    private static func livePersistAtomically(_ data: Data, _ url: URL) throws {
        let fileManager = FileManager.default
        let directoryURL = url.deletingLastPathComponent()
        let tempURL = directoryURL.appending(path: "\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: tempURL) }
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try data.write(to: tempURL)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: url)
        }
    }

    private static func livePreserveCorruptOriginal(_ url: URL) throws {
        let corruptURL = siblingURL(of: url, label: "corrupt")
        do {
            try FileManager.default.moveItem(at: url, to: corruptURL)
        } catch {
            let original = try Data(contentsOf: url)
            try original.write(to: corruptURL, options: .atomic)
        }
    }

    /// A copy, not a move: agents.json stays in place until the repaired
    /// snapshot replaces it.
    private static func livePreserveOriginalBeforeRepair(_ original: Data, _ url: URL) throws {
        try original.write(to: siblingURL(of: url, label: "premerge"), options: .atomic)
    }

    private static func siblingURL(of url: URL, label: String) -> URL {
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return url.deletingLastPathComponent()
            .appending(path: "\(url.lastPathComponent).\(label)-\(timestamp)-\(UUID().uuidString)")
    }
}

@MainActor
final class AgentProjectStore: ObservableObject {
    @Published private(set) var snapshot: AgentProjectSnapshot

    private let storageURL: URL
    private let workspaceSettingsStore: WorkspaceSettingsStore?
    private let persistence: AgentProjectPersistence
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// The file as loaded, when loading had to merge duplicate projects.
    /// Backed up before the first write replaces it.
    private var originalBeforeRepair: Data?

    var selectedAgentID: UUID {
        snapshot.selectedAgentID
    }

    var selectedProjectID: UUID? {
        snapshot.selectedProjectID
    }

    var selectedSession: ProjectSessionRecord? {
        session(agentID: snapshot.selectedAgentID, projectID: snapshot.selectedProjectID, in: snapshot)
    }

    var activeAgents: [AgentRecord] {
        snapshot.agents.filter { !$0.isArchived }
    }

    var activeProjects: [ProjectRecord] {
        snapshot.projects.filter { !$0.isArchived }
    }

    nonisolated static func defaultStorageURL() -> URL {
        let fileManager = FileManager.default
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupportURL
            .appendingPathComponent("Lorelei", isDirectory: true)
            .appendingPathComponent("agents.json", isDirectory: false)
    }

    /// The canonical form of a project folder path: absolute, no `.`/`..`
    /// segments, no repeated or trailing slashes.
    ///
    /// Purely lexical on purpose. `URL(fileURLWithPath:)` appends a trailing
    /// slash and `standardizedFileURL` drops a leading `/private` only when the
    /// folder exists, so URL-based normalization gives a different string for
    /// the same folder before and after it is created.
    nonisolated static func normalizedDirectoryPath(_ path: String) -> String {
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                if !components.isEmpty {
                    components.removeLast()
                }
            default:
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    nonisolated static func normalizedDirectoryPath(from url: URL) -> String {
        normalizedDirectoryPath(url.path(percentEncoded: false))
    }

    nonisolated static let fallbackProjectName = "Project"

    nonisolated static func defaultProjectName(from directoryURL: URL) -> String {
        defaultProjectName(folderLastComponent: directoryURL.standardizedFileURL.lastPathComponent)
    }

    nonisolated static func defaultProjectName(folderLastComponent: String) -> String {
        let name = folderLastComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallbackProjectName : name
    }

    static func makeLive(workspaceSettingsStore: WorkspaceSettingsStore? = nil) -> AgentProjectStore {
        do {
            return try AgentProjectStore(workspaceSettingsStore: workspaceSettingsStore)
        } catch {
            LoreleiDiagLog.log("agents: using in-memory fallback after store load failed \(error)")
            return makeTransientInMemory()
        }
    }

    static func makeTransientInMemory() -> AgentProjectStore {
        AgentProjectStore(transientInMemory: ())
    }

    init(
        storageURL: URL = AgentProjectStore.defaultStorageURL(),
        workspaceSettingsStore: WorkspaceSettingsStore? = nil,
        persistence: AgentProjectPersistence = .live
    ) throws {
        self.storageURL = storageURL
        self.workspaceSettingsStore = workspaceSettingsStore
        self.persistence = persistence

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        snapshot = try Self.makeBuiltInSnapshot(now: Date())
        snapshot = try loadOrCreateSnapshot()
    }

    private init(transientInMemory: Void) {
        storageURL = URL(fileURLWithPath: "/lorelei-transient-agents.json")
        workspaceSettingsStore = nil
        persistence = .memory()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        snapshot = Self.makeBuiltInSnapshotValue(now: Date())
    }

    @discardableResult
    func createAgent(name: String, title: String, instructions: String) throws -> AgentRecord {
        let trimmedName = try trimmedRequiredName(name)
        let now = Date()
        let agent = AgentRecord(
            id: UUID(),
            name: trimmedName,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            instructions: instructions,
            createdAt: now,
            updatedAt: now,
            appearanceSeed: Int.random(in: 0..<360),
            isArchived: false
        )
        var next = snapshot
        next.agents.append(agent)
        next.sessions.append(Self.makeGeneralSession(agentID: agent.id, now: now))
        try commit(next)
        return agent
    }

    @discardableResult
    func updateAgent(id: UUID, name: String, title: String, instructions: String) throws -> AgentRecord {
        guard let index = snapshot.agents.firstIndex(where: { $0.id == id }) else {
            throw AgentProjectStoreError.agentNotFound(id)
        }
        let trimmedName = try trimmedRequiredName(name)
        var next = snapshot
        next.agents[index].name = trimmedName
        next.agents[index].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        next.agents[index].instructions = instructions
        next.agents[index].updatedAt = Date()
        try commit(next)
        return next.agents[index]
    }

    func archiveAgent(id: UUID) throws {
        guard let index = snapshot.agents.firstIndex(where: { $0.id == id }) else {
            throw AgentProjectStoreError.agentNotFound(id)
        }
        if snapshot.agents[index].isArchived {
            return
        }
        let remainingActive = snapshot.agents.filter { !$0.isArchived && $0.id != id }
        guard !remainingActive.isEmpty else {
            throw AgentProjectStoreError.cannotArchiveLastActiveAgent
        }

        let now = Date()
        var next = snapshot
        next.agents[index].isArchived = true
        next.agents[index].updatedAt = now
        if next.selectedAgentID == id {
            let replacement = remainingActive[0]
            next.selectedAgentID = replacement.id
            if let projectID = next.selectedProjectID,
               let project = next.projects.first(where: { $0.id == projectID }),
               !project.isArchived {
                _ = ensureSession(agentID: replacement.id, projectID: projectID, now: now, in: &next)
            } else {
                next.selectedProjectID = nil
                _ = ensureSession(agentID: replacement.id, projectID: nil, now: now, in: &next)
            }
        }
        try commit(next)
    }

    /// Adds the folder as a project. When an archived project already owns
    /// the folder, that project comes back under the new name instead, with
    /// its sessions, so a folder can always be added again after archiving.
    @discardableResult
    func addProject(name: String, directoryURL: URL) throws -> ProjectRecord {
        let trimmedName = try trimmedRequiredName(name)
        let normalizedPath = Self.normalizedDirectoryPath(from: directoryURL)
        if let archivedIndex = snapshot.projects.firstIndex(where: { project in
            project.isArchived && project.directoryPath == normalizedPath
        }) {
            let now = Date()
            var next = snapshot
            next.projects[archivedIndex].isArchived = false
            next.projects[archivedIndex].name = trimmedName
            next.projects[archivedIndex].updatedAt = now
            next.projects[archivedIndex].lastOpenedAt = now
            try commit(next)
            return next.projects[archivedIndex]
        }
        let directoryPath = try uniqueDirectoryPath(from: directoryURL, excludingProjectID: nil, in: snapshot)
        let now = Date()
        let project = ProjectRecord(
            id: UUID(),
            name: trimmedName,
            directoryPath: directoryPath,
            createdAt: now,
            updatedAt: now,
            lastOpenedAt: now,
            isArchived: false
        )
        var next = snapshot
        next.projects.append(project)
        try commit(next)
        return project
    }

    @discardableResult
    func updateProject(id: UUID, name: String) throws -> ProjectRecord {
        guard let index = snapshot.projects.firstIndex(where: { $0.id == id }) else {
            throw AgentProjectStoreError.projectNotFound(id)
        }
        let trimmedName = try trimmedRequiredName(name)
        var next = snapshot
        next.projects[index].name = trimmedName
        next.projects[index].updatedAt = Date()
        try commit(next)
        return next.projects[index]
    }

    @discardableResult
    func repairProjectDirectory(id: UUID, directoryURL: URL) throws -> ProjectRecord {
        guard let index = snapshot.projects.firstIndex(where: { $0.id == id }) else {
            throw AgentProjectStoreError.projectNotFound(id)
        }
        let directoryPath = try uniqueDirectoryPath(from: directoryURL, excludingProjectID: id, in: snapshot)
        var next = snapshot
        next.projects[index].directoryPath = directoryPath
        next.projects[index].updatedAt = Date()
        try commit(next)
        return next.projects[index]
    }

    func archiveProject(id: UUID) throws {
        guard let index = snapshot.projects.firstIndex(where: { $0.id == id }) else {
            throw AgentProjectStoreError.projectNotFound(id)
        }
        if snapshot.projects[index].isArchived {
            return
        }

        let now = Date()
        var next = snapshot
        next.projects[index].isArchived = true
        next.projects[index].updatedAt = now
        if next.selectedProjectID == id {
            next.selectedProjectID = nil
            let session = ensureSession(agentID: next.selectedAgentID, projectID: nil, now: now, in: &next)
            if let sessionIndex = next.sessions.firstIndex(where: { $0.id == session.id }) {
                next.sessions[sessionIndex].lastUsedAt = now
                next.sessions[sessionIndex].updatedAt = now
            }
        }
        try commit(next)
    }

    @discardableResult
    func select(agentID: UUID, projectID: UUID?) throws -> ProjectSessionRecord? {
        try requireActiveAgent(id: agentID, in: snapshot)
        if let projectID {
            try requireActiveProject(id: projectID, in: snapshot)
        }

        let now = Date()
        var next = snapshot
        var session = ensureSession(agentID: agentID, projectID: projectID, now: now, in: &next)
        if let sessionIndex = next.sessions.firstIndex(where: { $0.id == session.id }) {
            next.sessions[sessionIndex].lastUsedAt = now
            next.sessions[sessionIndex].updatedAt = now
            session = next.sessions[sessionIndex]
        }
        if let projectID, let projectIndex = next.projects.firstIndex(where: { $0.id == projectID }) {
            next.projects[projectIndex].lastOpenedAt = now
        }
        next.selectedAgentID = agentID
        next.selectedProjectID = projectID
        try commit(next)
        return session
    }

    func setThreadID(_ threadID: String, for sessionID: UUID) throws {
        guard let index = snapshot.sessions.firstIndex(where: { $0.id == sessionID }) else {
            throw AgentProjectStoreError.sessionNotFound(sessionID)
        }
        let trimmedThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedThreadID.isEmpty else {
            throw AgentProjectStoreError.emptyThreadID
        }
        let now = Date()
        var next = snapshot
        next.sessions[index].threadID = trimmedThreadID
        next.sessions[index].updatedAt = now
        next.sessions[index].lastUsedAt = now
        try commit(next)
    }

    func clearSelectedSessionThreadID() throws {
        guard let selected = selectedSession,
              let index = snapshot.sessions.firstIndex(where: { $0.id == selected.id }),
              snapshot.sessions[index].agentID == snapshot.selectedAgentID,
              snapshot.sessions[index].projectID == snapshot.selectedProjectID
        else {
            throw AgentProjectStoreError.noSelectedSession
        }
        guard snapshot.sessions[index].threadID != nil else {
            return
        }

        let now = Date()
        var next = snapshot
        next.sessions[index].threadID = nil
        next.sessions[index].updatedAt = now
        next.sessions[index].lastUsedAt = now
        try commit(next)
    }

    private func loadOrCreateSnapshot() throws -> AgentProjectSnapshot {
        guard let data = try persistence.dataIfExists(storageURL) else {
            return try createDefaultSnapshot(migratingWorkspace: true)
        }

        do {
            var decoded = try decoder.decode(AgentProjectSnapshot.self, from: data)
            // Older builds stored folder paths in whichever form the
            // filesystem produced at the time (with or without a trailing
            // slash); canonicalize them instead of rejecting the file.
            for index in decoded.projects.indices
            where (decoded.projects[index].directoryPath as NSString).isAbsolutePath {
                decoded.projects[index].directoryPath = Self.normalizedDirectoryPath(
                    decoded.projects[index].directoryPath
                )
            }
            let merge = Self.mergingProjectsWithSameDirectory(decoded)
            try Self.validate(merge.snapshot)
            if merge.didMerge {
                originalBeforeRepair = data
            }
            return merge.snapshot
        } catch {
            do {
                try persistence.preserveCorruptOriginal(storageURL)
            } catch {
                throw AgentProjectStoreError.corruptBackupFailed
            }
            return try createDefaultSnapshot(migratingWorkspace: false)
        }
    }

    private func createDefaultSnapshot(migratingWorkspace: Bool) throws -> AgentProjectSnapshot {
        let now = Date()
        var next = try Self.makeBuiltInSnapshot(now: now)
        let migratedPath = migratingWorkspace
            ? workspaceSettingsStore?.peekSelectedWorkspacePathForMigration()
            : nil
        if let migratedPath {
            next = try Self.applyingMigratedWorkspace(migratedPath, to: next, now: now)
        }
        try commit(next)
        if migratedPath != nil {
            workspaceSettingsStore?.markSelectedWorkspacePathMigrationConsumed()
        }
        return next
    }

    private func commit(_ snapshot: AgentProjectSnapshot) throws {
        try Self.validate(snapshot)
        try persist(snapshot)
        self.snapshot = snapshot
    }

    private func persist(_ snapshot: AgentProjectSnapshot) throws {
        let data: Data
        do {
            data = try encoder.encode(snapshot)
        } catch {
            throw AgentProjectStoreError.writeFailed
        }

        if let originalBeforeRepair {
            // Never replace a file Lorelei repaired without keeping it.
            do {
                try persistence.preserveOriginalBeforeRepair(originalBeforeRepair, storageURL)
            } catch {
                throw AgentProjectStoreError.writeFailed
            }
            self.originalBeforeRepair = nil
        }

        do {
            try persistence.persistAtomically(data, storageURL)
        } catch {
            throw AgentProjectStoreError.writeFailed
        }
    }

    private func trimmedRequiredName(_ name: String) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw AgentProjectStoreError.emptyName
        }
        return trimmedName
    }

    private func uniqueDirectoryPath(
        from directoryURL: URL,
        excludingProjectID: UUID?,
        in snapshot: AgentProjectSnapshot
    ) throws -> String {
        let directoryPath = Self.normalizedDirectoryPath(from: directoryURL)
        if snapshot.projects.contains(where: { project in
            project.id != excludingProjectID && project.directoryPath == directoryPath
        }) {
            throw AgentProjectStoreError.duplicateProjectDirectory(directoryPath)
        }
        return directoryPath
    }

    private func requireActiveAgent(id: UUID, in snapshot: AgentProjectSnapshot) throws {
        guard snapshot.agents.contains(where: { $0.id == id && !$0.isArchived }) else {
            throw AgentProjectStoreError.agentNotFound(id)
        }
    }

    private func requireActiveProject(id: UUID, in snapshot: AgentProjectSnapshot) throws {
        guard snapshot.projects.contains(where: { $0.id == id && !$0.isArchived }) else {
            throw AgentProjectStoreError.projectNotFound(id)
        }
    }

    @discardableResult
    private func ensureSession(
        agentID: UUID,
        projectID: UUID?,
        now: Date,
        in snapshot: inout AgentProjectSnapshot
    ) -> ProjectSessionRecord {
        if let existing = session(agentID: agentID, projectID: projectID, in: snapshot) {
            return existing
        }
        let created = ProjectSessionRecord(
            id: UUID(),
            agentID: agentID,
            projectID: projectID,
            threadID: nil,
            createdAt: now,
            updatedAt: now,
            lastUsedAt: now
        )
        snapshot.sessions.append(created)
        return created
    }

    private func session(
        agentID: UUID,
        projectID: UUID?,
        in snapshot: AgentProjectSnapshot
    ) -> ProjectSessionRecord? {
        snapshot.sessions.first { session in
            session.agentID == agentID && session.projectID == projectID
        }
    }

    private static func makeBuiltInSnapshot(now: Date) throws -> AgentProjectSnapshot {
        let snapshot = makeBuiltInSnapshotValue(now: now)
        try validate(snapshot)
        return snapshot
    }

    private static func makeBuiltInSnapshotValue(now: Date) -> AgentProjectSnapshot {
        let agent = AgentRecord(
            id: UUID(),
            name: "Lorelei",
            title: "",
            instructions: "",
            createdAt: now,
            updatedAt: now,
            appearanceSeed: Int.random(in: 0..<360),
            isArchived: false
        )
        let session = makeGeneralSession(agentID: agent.id, now: now)
        return AgentProjectSnapshot(
            schemaVersion: AgentProjectSnapshot.currentSchemaVersion,
            agents: [agent],
            projects: [],
            sessions: [session],
            selectedAgentID: agent.id,
            selectedProjectID: nil
        )
    }

    private static func makeGeneralSession(agentID: UUID, now: Date) -> ProjectSessionRecord {
        ProjectSessionRecord(
            id: UUID(),
            agentID: agentID,
            projectID: nil,
            threadID: nil,
            createdAt: now,
            updatedAt: now,
            lastUsedAt: now
        )
    }

    private static func applyingMigratedWorkspace(
        _ path: String,
        to snapshot: AgentProjectSnapshot,
        now: Date
    ) throws -> AgentProjectSnapshot {
        let directoryPath = normalizedDirectoryPath(path)
        if snapshot.projects.contains(where: { $0.directoryPath == directoryPath }) {
            return snapshot
        }

        let name = defaultProjectName(folderLastComponent: (directoryPath as NSString).lastPathComponent)

        var next = snapshot
        let project = ProjectRecord(
            id: UUID(),
            name: name,
            directoryPath: directoryPath,
            createdAt: now,
            updatedAt: now,
            lastOpenedAt: now,
            isArchived: false
        )
        next.projects.append(project)
        let session = ProjectSessionRecord(
            id: UUID(),
            agentID: next.selectedAgentID,
            projectID: project.id,
            threadID: nil,
            createdAt: now,
            updatedAt: now,
            lastUsedAt: now
        )
        next.sessions.append(session)
        next.selectedProjectID = project.id
        try validate(next)
        return next
    }

    /// Older builds could store one folder twice in forms that normalize to
    /// the same path (for example with and without a trailing slash).
    /// Rejecting that would reset the whole file, so loading keeps one
    /// project per folder instead.
    ///
    /// The survivor is the first active project for the folder in file
    /// order, or the first one if all are archived. The selection and the
    /// sessions of the dropped projects move to it. Where an agent then has
    /// two sessions for the survivor, the one that has a thread is kept,
    /// then the most recently used one, then the earlier one in the file.
    private static func mergingProjectsWithSameDirectory(
        _ snapshot: AgentProjectSnapshot
    ) -> (snapshot: AgentProjectSnapshot, didMerge: Bool) {
        var projectsByPath: [String: [ProjectRecord]] = [:]
        for project in snapshot.projects {
            projectsByPath[project.directoryPath, default: []].append(project)
        }
        var survivorIDs: [UUID: UUID] = [:]
        for group in projectsByPath.values where group.count > 1 {
            let survivor = group.first { !$0.isArchived } ?? group[0]
            for project in group where project.id != survivor.id {
                survivorIDs[project.id] = survivor.id
            }
        }
        guard !survivorIDs.isEmpty else {
            return (snapshot, false)
        }
        for (droppedID, survivorID) in survivorIDs {
            LoreleiDiagLog.log("agents: merged duplicate project \(droppedID) into project \(survivorID)")
        }

        var merged = snapshot
        merged.projects.removeAll { survivorIDs[$0.id] != nil }
        if let selectedProjectID = merged.selectedProjectID {
            merged.selectedProjectID = survivorIDs[selectedProjectID] ?? selectedProjectID
        }

        let remapped = snapshot.sessions.map { session -> ProjectSessionRecord in
            guard let projectID = session.projectID, let survivorID = survivorIDs[projectID] else {
                return session
            }
            return ProjectSessionRecord(
                id: session.id,
                agentID: session.agentID,
                projectID: survivorID,
                threadID: session.threadID,
                createdAt: session.createdAt,
                updatedAt: session.updatedAt,
                lastUsedAt: session.lastUsedAt
            )
        }
        func isPreferred(_ candidate: ProjectSessionRecord, over kept: ProjectSessionRecord) -> Bool {
            if (candidate.threadID != nil) != (kept.threadID != nil) {
                return candidate.threadID != nil
            }
            return candidate.lastUsedAt > kept.lastUsedAt
        }
        func pairKey(_ session: ProjectSessionRecord) -> String {
            "\(session.agentID.uuidString)|\(session.projectID?.uuidString ?? "")"
        }
        var keptByPair: [String: ProjectSessionRecord] = [:]
        for session in remapped {
            let pair = pairKey(session)
            if let kept = keptByPair[pair], !isPreferred(session, over: kept) {
                continue
            }
            keptByPair[pair] = session
        }
        let keptIDs = Set(keptByPair.values.map(\.id))
        for session in remapped where !keptIDs.contains(session.id) {
            let kept = keptByPair[pairKey(session)]
            // IDs only: the thread ID is what recovers the conversation.
            LoreleiDiagLog.log(
                "agents: dropped duplicate session \(session.id) thread \(session.threadID ?? "none")"
                    + " in favor of session \(kept?.id.uuidString ?? "none")"
            )
        }
        merged.sessions = remapped.filter { keptIDs.contains($0.id) }
        return (merged, true)
    }

    private static func validate(_ snapshot: AgentProjectSnapshot) throws {
        guard snapshot.schemaVersion == AgentProjectSnapshot.currentSchemaVersion else {
            throw SnapshotValidationError.invalid
        }

        let agentIDs = snapshot.agents.map(\.id)
        let projectIDs = snapshot.projects.map(\.id)
        let sessionIDs = snapshot.sessions.map(\.id)
        guard Set(agentIDs).count == agentIDs.count,
              Set(projectIDs).count == projectIDs.count,
              Set(sessionIDs).count == sessionIDs.count else {
            throw SnapshotValidationError.invalid
        }

        guard snapshot.agents.contains(where: { !$0.isArchived }) else {
            throw SnapshotValidationError.invalid
        }

        guard let selectedAgent = snapshot.agents.first(where: { $0.id == snapshot.selectedAgentID }),
              !selectedAgent.isArchived else {
            throw SnapshotValidationError.invalid
        }

        if let selectedProjectID = snapshot.selectedProjectID {
            guard let selectedProject = snapshot.projects.first(where: { $0.id == selectedProjectID }),
                  !selectedProject.isArchived else {
                throw SnapshotValidationError.invalid
            }
        }

        let agentIDSet = Set(agentIDs)
        let projectIDSet = Set(projectIDs)
        var sessionPairs = Set<String>()
        for session in snapshot.sessions {
            guard agentIDSet.contains(session.agentID) else {
                throw SnapshotValidationError.invalid
            }
            if let projectID = session.projectID {
                guard projectIDSet.contains(projectID) else {
                    throw SnapshotValidationError.invalid
                }
            }
            if let threadID = session.threadID {
                let trimmedThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedThreadID.isEmpty, threadID == trimmedThreadID else {
                    throw SnapshotValidationError.invalid
                }
            }
            let pairKey = "\(session.agentID.uuidString)|\(session.projectID?.uuidString ?? "")"
            guard sessionPairs.insert(pairKey).inserted else {
                throw SnapshotValidationError.invalid
            }
        }

        guard snapshot.sessions.contains(where: { session in
            session.agentID == snapshot.selectedAgentID && session.projectID == snapshot.selectedProjectID
        }) else {
            throw SnapshotValidationError.invalid
        }

        for agent in snapshot.agents {
            let trimmedName = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, agent.name == trimmedName else {
                throw SnapshotValidationError.invalid
            }
            guard snapshot.sessions.contains(where: { $0.agentID == agent.id && $0.projectID == nil }) else {
                throw SnapshotValidationError.invalid
            }
        }

        var directoryPaths = Set<String>()
        for project in snapshot.projects {
            let trimmedName = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, project.name == trimmedName else {
                throw SnapshotValidationError.invalid
            }
            guard !project.directoryPath.isEmpty,
                  (project.directoryPath as NSString).isAbsolutePath else {
                throw SnapshotValidationError.invalid
            }
            guard project.directoryPath == normalizedDirectoryPath(project.directoryPath) else {
                throw SnapshotValidationError.invalid
            }
            guard directoryPaths.insert(project.directoryPath).inserted else {
                throw SnapshotValidationError.invalid
            }
        }
    }
}

private enum SnapshotValidationError: Error {
    case invalid
}

nonisolated private final class AgentProjectMemoryBox: @unchecked Sendable {
    nonisolated(unsafe) var data: Data?
}
