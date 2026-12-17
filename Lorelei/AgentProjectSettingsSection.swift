//
//  AgentProjectSettingsSection.swift
//  Lorelei
//
//  Compact Agents & Projects management for the settings panel.
//

import AppKit
import SwiftUI

struct AgentProjectSettingsSection: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject private var agentProjectStore: AgentProjectStore

    @State private var presentedSheet: ManagementSheet?
    @State private var inlineError: String?

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        _agentProjectStore = ObservedObject(wrappedValue: companionManager.agentProjectStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            agentsBlock
            projectsBlock

            if let inlineError {
                Text(inlineError)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Colors.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(item: $presentedSheet) { sheet in
            switch sheet {
            case let .agent(draft):
                AgentEditorSheet(
                    draft: draft,
                    onCancel: { deferredAction { presentedSheet = nil } },
                    onSave: { updatedDraft in
                        saveAgent(updatedDraft)
                    }
                )
            case let .renameProject(draft):
                ProjectRenameSheet(
                    draft: draft,
                    onCancel: { deferredAction { presentedSheet = nil } },
                    onSave: { updatedDraft in
                        saveProjectName(updatedDraft)
                    }
                )
            }
        }
    }

    private var agentsBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            subsectionHeader("Agents") {
                Button("New") {
                    deferredAction {
                        inlineError = nil
                        presentedSheet = .agent(.create())
                    }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()
            }

            HeightCappedSettingsList(maxHeight: AgentProjectPresentation.settingsListMaxHeight) {
                ForEach(agentProjectStore.activeAgents) { agent in
                    agentRow(agent)
                }
            }
        }
    }

    private var projectsBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            subsectionHeader("Projects") {
                Button("Add") {
                    deferredAction { addProject() }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()
            }

            Text("General is always available and has no folder.")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)

            if agentProjectStore.activeProjects.isEmpty {
                Text("No projects yet.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(rowBackground)
            } else {
                HeightCappedSettingsList(maxHeight: AgentProjectPresentation.settingsListMaxHeight) {
                    ForEach(agentProjectStore.activeProjects) { project in
                        projectRow(project)
                    }
                }
            }
        }
    }

    private func agentRow(_ agent: AgentRecord) -> some View {
        let canArchive = AgentProjectPresentation.canArchiveAgent(
            activeAgentCount: agentProjectStore.activeAgents.count
        )

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !agent.title.isEmpty {
                    Text(agent.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Edit") {
                deferredAction {
                    inlineError = nil
                    presentedSheet = .agent(.edit(agent))
                }
            }
            .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
            .pointerCursor()

            Button("Archive") {
                deferredAction { archiveAgent(agent) }
            }
            .buttonStyle(AgentProjectSettingsButtonStyle(kind: .smallSecondary))
            .disabled(!canArchive)
            .pointerCursor(isEnabled: canArchive)
            .help(canArchive ? "Archive this agent" : AgentProjectPresentation.storeErrorText(.cannotArchiveLastActiveAgent))
        }
        .padding(8)
        .background(rowBackground)
    }

    private func projectRow(_ project: ProjectRecord) -> some View {
        let isValidDirectory = AgentProjectPresentation.isValidDirectory(project.directoryPath)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(
                        AgentProjectPresentation.projectDetailText(
                            path: project.directoryPath,
                            isValidDirectory: isValidDirectory
                        )
                    )
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isValidDirectory ? Color.secondary : DS.Colors.warningText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 6) {
                Button("Rename") {
                    deferredAction {
                        inlineError = nil
                        presentedSheet = .renameProject(.init(id: project.id, name: project.name))
                    }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()

                Button("Repair") {
                    deferredAction { repairProject(project) }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()

                Button("Archive") {
                    deferredAction { archiveProject(project) }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .smallSecondary))
                .pointerCursor()
            }
        }
        .padding(8)
        .background(rowBackground)
    }

    private func subsectionHeader<Action: View>(
        _ title: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            action()
        }
    }

    private func addProject() {
        inlineError = nil
        guard let directoryURL = presentDirectoryPanel(title: "Add Project", prompt: "Add") else {
            return
        }
        do {
            let name = AgentProjectPresentation.defaultProjectName(from: directoryURL)
            let project = try agentProjectStore.addProject(name: name, directoryURL: directoryURL)
            companionManager.selectSession(
                agentID: agentProjectStore.selectedAgentID,
                projectID: project.id
            )
        } catch let error as AgentProjectStoreError {
            inlineError = AgentProjectPresentation.storeErrorText(error)
        } catch {
            inlineError = AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func repairProject(_ project: ProjectRecord) {
        inlineError = nil
        guard let directoryURL = presentDirectoryPanel(title: "Repair Project Folder", prompt: "Choose") else {
            return
        }
        do {
            let repaired = try agentProjectStore.repairProjectDirectory(
                id: project.id,
                directoryURL: directoryURL
            )
            if repaired.id == agentProjectStore.selectedProjectID {
                companionManager.selectSession(
                    agentID: agentProjectStore.selectedAgentID,
                    projectID: repaired.id
                )
            }
        } catch let error as AgentProjectStoreError {
            inlineError = AgentProjectPresentation.storeErrorText(error)
        } catch {
            inlineError = AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func archiveAgent(_ agent: AgentRecord) {
        inlineError = nil
        let wasSelected = agent.id == agentProjectStore.selectedAgentID
        do {
            try agentProjectStore.archiveAgent(id: agent.id)
            if wasSelected {
                companionManager.selectSession(
                    agentID: agentProjectStore.selectedAgentID,
                    projectID: agentProjectStore.selectedProjectID
                )
            }
        } catch let error as AgentProjectStoreError {
            inlineError = AgentProjectPresentation.storeErrorText(error)
        } catch {
            inlineError = AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func archiveProject(_ project: ProjectRecord) {
        inlineError = nil
        let wasSelected = project.id == agentProjectStore.selectedProjectID
        do {
            try agentProjectStore.archiveProject(id: project.id)
            if wasSelected {
                companionManager.selectSession(
                    agentID: agentProjectStore.selectedAgentID,
                    projectID: nil
                )
            }
        } catch let error as AgentProjectStoreError {
            inlineError = AgentProjectPresentation.storeErrorText(error)
        } catch {
            inlineError = AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func saveAgent(_ draft: AgentEditorDraft) -> String? {
        inlineError = nil
        do {
            if let existingID = draft.existingID {
                _ = try agentProjectStore.updateAgent(
                    id: existingID,
                    name: draft.name,
                    title: draft.title,
                    instructions: draft.instructions
                )
            } else {
                let agent = try agentProjectStore.createAgent(
                    name: draft.name,
                    title: draft.title,
                    instructions: draft.instructions
                )
                companionManager.selectSession(
                    agentID: agent.id,
                    projectID: agentProjectStore.selectedProjectID
                )
            }
            presentedSheet = nil
            return nil
        } catch let error as AgentProjectStoreError {
            return AgentProjectPresentation.storeErrorText(error)
        } catch {
            return AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func saveProjectName(_ draft: ProjectRenameDraft) -> String? {
        inlineError = nil
        do {
            _ = try agentProjectStore.updateProject(id: draft.id, name: draft.name)
            presentedSheet = nil
            return nil
        } catch let error as AgentProjectStoreError {
            return AgentProjectPresentation.storeErrorText(error)
        } catch {
            return AgentProjectPresentation.storeErrorText(.writeFailed)
        }
    }

    private func presentDirectoryPanel(title: String, prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK else {
            return nil
        }
        return panel.url
    }

    private var rowBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(.black.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(.white.opacity(0.10), lineWidth: 0.7)
            )
    }
}

private enum ManagementSheet: Identifiable {
    case agent(AgentEditorDraft)
    case renameProject(ProjectRenameDraft)

    var id: String {
        switch self {
        case let .agent(draft):
            "agent-\(draft.existingID?.uuidString ?? "new")"
        case let .renameProject(draft):
            "project-\(draft.id.uuidString)"
        }
    }
}

struct AgentEditorDraft: Equatable {
    var existingID: UUID?
    var name: String
    var title: String
    var instructions: String

    static func create() -> AgentEditorDraft {
        AgentEditorDraft(existingID: nil, name: "", title: "", instructions: "")
    }

    static func edit(_ agent: AgentRecord) -> AgentEditorDraft {
        AgentEditorDraft(
            existingID: agent.id,
            name: agent.name,
            title: agent.title,
            instructions: agent.instructions
        )
    }

    var isNew: Bool {
        existingID == nil
    }
}

struct ProjectRenameDraft: Equatable, Identifiable {
    let id: UUID
    var name: String
}

private struct AgentEditorSheet: View {
    @State private var draft: AgentEditorDraft
    @State private var validationError: String?
    let onCancel: () -> Void
    let onSave: (AgentEditorDraft) -> String?

    init(
        draft: AgentEditorDraft,
        onCancel: @escaping () -> Void,
        onSave: @escaping (AgentEditorDraft) -> String?
    ) {
        _draft = State(initialValue: draft)
        self.onCancel = onCancel
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "New Agent" : "Edit Agent")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            labeledField("Name", required: true) {
                TextField("Name", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
            }

            labeledField("Title") {
                TextField("Title", text: $draft.title)
                    .textFieldStyle(.roundedBorder)
            }

            labeledField("Instructions") {
                TextEditor(text: $draft.instructions)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 88)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(.black.opacity(0.18))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.white.opacity(0.10), lineWidth: 0.7)
                    )
            }

            if let validationError {
                Text(validationError)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Colors.warningText)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    deferredAction { onCancel() }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .secondary))
                .pointerCursor()

                Button("Save") {
                    deferredAction { commit() }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func commit() {
        guard let trimmedName = AgentProjectPresentation.requiredName(draft.name) else {
            validationError = AgentProjectPresentation.storeErrorText(.emptyName)
            return
        }
        validationError = nil
        var next = draft
        next.name = trimmedName
        if let error = onSave(next) {
            validationError = error
        }
    }

    private func labeledField<Content: View>(
        _ title: String,
        required: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if required {
                    Text("Required")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            content()
        }
    }
}

private struct ProjectRenameSheet: View {
    @State private var draft: ProjectRenameDraft
    @State private var validationError: String?
    let onCancel: () -> Void
    let onSave: (ProjectRenameDraft) -> String?

    init(
        draft: ProjectRenameDraft,
        onCancel: @escaping () -> Void,
        onSave: @escaping (ProjectRenameDraft) -> String?
    ) {
        _draft = State(initialValue: draft)
        self.onCancel = onCancel
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Project")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Name")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField("Name", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
            }

            if let validationError {
                Text(validationError)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Colors.warningText)
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") {
                    deferredAction { onCancel() }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .secondary))
                .pointerCursor()

                Button("Save") {
                    deferredAction { commit() }
                }
                .buttonStyle(AgentProjectSettingsButtonStyle(kind: .small))
                .pointerCursor()
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func commit() {
        guard let trimmedName = AgentProjectPresentation.requiredName(draft.name) else {
            validationError = AgentProjectPresentation.storeErrorText(.emptyName)
            return
        }
        validationError = nil
        var next = draft
        next.name = trimmedName
        if let error = onSave(next) {
            validationError = error
        }
    }
}

private struct HeightCappedSettingsList<Content: View>: View {
    var maxHeight: Double
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                content()
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: HeightCappedSettingsListHeightKey.self,
                        value: proxy.size.height
                    )
                }
            }
        }
        .onPreferenceChange(HeightCappedSettingsListHeightKey.self) { contentHeight = $0 }
        .frame(height: min(max(contentHeight, 1), CGFloat(maxHeight)), alignment: .top)
        .scrollBounceBehavior(.basedOnSize)
    }
}

private struct HeightCappedSettingsListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Mirrors `CompanionPanelView`'s private `PanelButtonStyle`.
private struct AgentProjectSettingsButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    enum Kind {
        case secondary
        case small
        case smallSecondary
    }

    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: isCompact ? 11 : 12, weight: .semibold))
            .foregroundColor(foregroundColor)
            .padding(.horizontal, isCompact ? 10 : 12)
            .padding(.vertical, isCompact ? 4 : 7)
            .background(background)
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
    }

    private var isCompact: Bool {
        switch kind {
        case .small, .smallSecondary:
            true
        case .secondary:
            false
        }
    }

    private var usesAccentFill: Bool {
        kind == .small
    }

    private var foregroundColor: Color {
        usesAccentFill ? DS.Colors.textOnAccent : DS.Colors.textSecondary
    }

    private var background: some View {
        RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
            .fill(fillColor)
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                    .stroke(usesAccentFill ? Color.clear : DS.Colors.borderSubtle, lineWidth: 0.7)
            )
    }

    private var fillColor: Color {
        usesAccentFill ? DS.Colors.accent : DS.Colors.surface2
    }
}
