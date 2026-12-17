//
//  AgentProjectContextRow.swift
//  Lorelei
//
//  Compact Agent/Project pickers for the expanded island panel.
//

import SwiftUI

struct AgentProjectContextRow: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject private var agentProjectStore: AgentProjectStore

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        _agentProjectStore = ObservedObject(wrappedValue: companionManager.agentProjectStore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                agentMenu
                projectMenu

                Spacer(minLength: 4)

                if companionManager.isSelectionLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(DS.Colors.textSecondary)
                        .accessibilityLabel("Loading session")
                        .allowsHitTesting(false)
                }
            }

            if let selectionError = companionManager.selectionError {
                Text(AgentProjectPresentation.selectionErrorText(selectionError))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(DS.Colors.warningText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel(AgentProjectPresentation.selectionErrorText(selectionError))
            }
        }
    }

    private var agentMenu: some View {
        Menu {
            ForEach(agentProjectStore.activeAgents) { agent in
                Button {
                    deferredAction {
                        select(agentID: agent.id, projectID: agentProjectStore.selectedProjectID)
                    }
                } label: {
                    menuItemLabel(
                        agent.name,
                        isSelected: agent.id == agentProjectStore.selectedAgentID
                    )
                }
            }
        } label: {
            contextMenuLabel(
                title: AgentProjectPresentation.agentMenuTitle(selectedAgent: companionManager.selectedAgent),
                systemImage: "person"
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .help("Agent")
        .accessibilityLabel("Agent")
        .accessibilityValue(
            AgentProjectPresentation.agentMenuTitle(selectedAgent: companionManager.selectedAgent)
        )
    }

    private var projectMenu: some View {
        Menu {
            Button {
                deferredAction {
                    select(agentID: agentProjectStore.selectedAgentID, projectID: nil)
                }
            } label: {
                menuItemLabel(
                    AgentProjectPresentation.generalProjectName,
                    isSelected: agentProjectStore.selectedProjectID == nil
                )
            }

            if !agentProjectStore.activeProjects.isEmpty {
                Divider()
                ForEach(agentProjectStore.activeProjects) { project in
                    Button {
                        deferredAction {
                            select(agentID: agentProjectStore.selectedAgentID, projectID: project.id)
                        }
                    } label: {
                        menuItemLabel(
                            project.name,
                            isSelected: project.id == agentProjectStore.selectedProjectID
                        )
                    }
                }
            }
        } label: {
            contextMenuLabel(
                title: AgentProjectPresentation.projectMenuTitle(selectedProject: companionManager.selectedProject),
                systemImage: "folder"
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .help("Project")
        .accessibilityLabel("Project")
        .accessibilityValue(
            AgentProjectPresentation.projectMenuTitle(selectedProject: companionManager.selectedProject)
        )
    }

    private func contextMenuLabel(title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(DS.Colors.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func menuItemLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    private func select(agentID: UUID, projectID: UUID?) {
        guard AgentProjectPresentation.shouldSelect(
            agentID: agentID,
            projectID: projectID,
            selectedAgentID: agentProjectStore.selectedAgentID,
            selectedProjectID: agentProjectStore.selectedProjectID
        ) else {
            return
        }
        companionManager.selectSession(agentID: agentID, projectID: projectID)
    }
}
