import RoachNetCore
import RoachNetDesign
import SwiftUI

enum OrgGoalTree {
    struct Row: Identifiable, Equatable {
        let goal: OrgDeskGoal
        let depth: Int
        var id: String { goal.id }
    }

    static func rows(_ goals: [OrgDeskGoal]) -> [Row] {
        let ids = Set(goals.map(\.id))
        var children: [String: [OrgDeskGoal]] = [:]
        var roots: [OrgDeskGoal] = []
        for goal in goals {
            if let parent = goal.parentId, parent != goal.id, ids.contains(parent) {
                children[parent, default: []].append(goal)
            } else {
                roots.append(goal)
            }
        }
        var rows: [Row] = []
        var placed = Set<String>()
        func place(_ goal: OrgDeskGoal, depth: Int) {
            guard placed.insert(goal.id).inserted else { return }
            rows.append(Row(goal: goal, depth: depth))
            for child in children[goal.id] ?? [] { place(child, depth: min(depth + 1, 8)) }
        }
        for root in roots { place(root, depth: 0) }
        for goal in goals where !placed.contains(goal.id) { place(goal, depth: 0) }
        return rows
    }

    static func subtree(of id: String, in goals: [OrgDeskGoal]) -> Set<String> {
        var found: Set<String> = [id]
        var frontier = [id]
        while let current = frontier.popLast() {
            for goal in goals where goal.parentId == current && !found.contains(goal.id) {
                found.insert(goal.id)
                frontier.append(goal.id)
            }
        }
        return found
    }
}

struct OrgGoalsBoard: View {
    @ObservedObject var store: OrgBoardStore
    let companyID: String
    let agents: [OrgDeskAgent]
    let config: RoachNetInstallerConfig

    enum Filter: String, CaseIterable, Identifiable {
        case open = "Open"
        case achieved = "Achieved"
        case all = "All"
        var id: String { rawValue }
    }

    @State private var filter: Filter = .open
    @State private var newTitle = ""
    @State private var newLevel = "company"
    @State private var newParent = ""
    @State private var newOwner = ""
    @State private var expanded: String?
    @State private var draft = Draft()

    struct Draft: Equatable {
        var title = ""
        var description = ""
        var level = "task"
        var parent = ""
        var owner = ""
    }

    private var owners: [OrgDeskAgent] { agents.filter { $0.status != "terminated" } }

    private var shown: [OrgDeskGoal] {
        switch filter {
        case .open: return store.goals.filter(\.isOpen)
        case .achieved: return store.goals.filter { $0.status == "achieved" }
        case .all: return store.goals
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            newGoalPanel
            RoachPanel {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        RoachKicker("Goals")
                        Picker("Show", selection: $filter) {
                            ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 300)
                        .accessibilityIdentifier("org.goals.filter")
                        Spacer()
                        Text("\(shown.count) of \(store.goals.count)")
                            .font(.roach(size: 11, design: .monospaced))
                            .foregroundStyle(RoachPalette.muted)
                    }
                    let rows = OrgGoalTree.rows(shown)
                    if rows.isEmpty {
                        OrgBoardEmptyLine(
                            systemName: "scope",
                            text: filter == .open
                                ? "No open goals. Add the company's first one above; agents see the goal their issue serves."
                                : "No goals match this filter.")
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().overlay(RoachPalette.border) }
                        goalRow(row)
                    }
                }
            }
        }
    }

    private var newGoalPanel: some View {
        RoachInsetPanel {
            VStack(alignment: .leading, spacing: 10) {
                RoachKicker("Add a goal")
                HStack(alignment: .bottom, spacing: 12) {
                    RoachInlineField(title: "Title", value: $newTitle, placeholder: "Ship RoachNet 1.1.4")
                        .onSubmit(create)
                        .accessibilityIdentifier("org.goal.title")
                    Picker("Level", selection: $newLevel) {
                        ForEach(OrgDeskWords.goalLevels, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .frame(width: 150)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("org.goal.level")
                    Picker("Under", selection: $newParent) {
                        Text("Nothing").tag("")
                        ForEach(store.goals.filter(\.isOpen)) { Text($0.title).tag($0.id) }
                    }
                    .frame(width: 210)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("org.goal.parent")
                    Picker("Owner", selection: $newOwner) {
                        Text("Nobody yet").tag("")
                        ForEach(owners) { Text($0.name).tag($0.id) }
                    }
                    .frame(width: 190)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("org.goal.owner")
                    Button("Add goal", action: create)
                        .buttonStyle(RoachPrimaryButtonStyle())
                        .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                        .padding(.bottom, 4)
                        .accessibilityIdentifier("org.goal.create")
                }
                Text("A new goal starts as planned. Set it active when work on it begins, and achieved when it's met.")
                    .font(.roach(size: 11))
                    .foregroundStyle(RoachPalette.muted)
            }
        }
    }

    private func create() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        var body: [String: Any] = ["title": title, "level": newLevel]
        if !newParent.isEmpty { body["parentId"] = newParent }
        if !newOwner.isEmpty { body["ownerAgentId"] = newOwner }
        Task {
            await store.act(
                .goals, company: companyID, using: config, success: "Added \(title).", "POST", "/goals", body)
            if store.errorMessage == nil {
                newTitle = ""
                newParent = ""
            }
        }
    }

    private func goalRow(_ row: OrgGoalTree.Row) -> some View {
        let goal = row.goal
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Button {
                    toggle(goal)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: expanded == goal.id ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(RoachPalette.muted)
                            .accessibilityHidden(true)
                        Text(goal.title)
                            .font(.roach(size: 14, weight: row.depth == 0 ? .semibold : .medium))
                            .foregroundStyle(goal.status == "cancelled" ? RoachPalette.muted : RoachPalette.text)
                            .strikethrough(goal.status == "cancelled")
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(goal.title)
                .accessibilityValue(
                    "\(goal.level.capitalized) goal, \(OrgDeskWords.status(goal.status))\(row.depth > 0 ? ", under \(parentTitle(goal) ?? "another goal")" : "")"
                )
                .accessibilityHint(
                    expanded == goal.id ? "Hides the goal's details" : "Shows the goal's details to edit")
                RoachTag(goal.level.capitalized, accent: RoachPalette.cyan)
                statusMenu(goal)
                ownerMenu(goal)
            }
            .padding(.leading, CGFloat(row.depth) * 18)
            if expanded == goal.id { goalDetail(goal) }
        }
        .padding(.vertical, 3)
        .accessibilityIdentifier("org.goal.\(goal.id)")
    }

    private func toggle(_ goal: OrgDeskGoal) {
        if expanded == goal.id {
            expanded = nil
            return
        }
        expanded = goal.id
        draft = Draft(
            title: goal.title, description: goal.description ?? "", level: goal.level,
            parent: goal.parentId ?? "", owner: goal.ownerAgentId ?? "")
    }

    private func parentTitle(_ goal: OrgDeskGoal) -> String? {
        goal.parentId.flatMap { id in store.goals.first { $0.id == id }?.title }
    }

    private func statusMenu(_ goal: OrgDeskGoal) -> some View {
        Menu {
            ForEach(OrgDeskWords.goalStatuses, id: \.self) { status in
                Button(OrgDeskWords.status(status)) {
                    Task {
                        await store.act(
                            .goals, company: companyID, using: config,
                            success: "\(goal.title) is \(OrgDeskWords.status(status).lowercased()).",
                            "PATCH", "/goals/\(goal.id)", ["status": status])
                    }
                }
                .disabled(status == goal.status)
            }
        } label: {
            Text(OrgDeskWords.status(goal.status))
                .font(.roach(size: 11, weight: .semibold))
                .foregroundStyle(OrgDeskWords.statusAccent(goal.status))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Status of \(goal.title): \(OrgDeskWords.status(goal.status))")
    }

    private func ownerMenu(_ goal: OrgDeskGoal) -> some View {
        let owner = goal.ownerAgentId.flatMap { id in agents.first { $0.id == id }?.name }
        return Menu {
            Button("Nobody") {
                Task {
                    await store.act(
                        .goals, company: companyID, using: config, success: "\(goal.title) has no owner now.",
                        "PATCH", "/goals/\(goal.id)", ["ownerAgentId": NSNull()])
                }
            }
            .disabled(goal.ownerAgentId == nil)
            ForEach(owners) { agent in
                Button(agent.name) {
                    Task {
                        await store.act(
                            .goals, company: companyID, using: config, success: "\(agent.name) owns \(goal.title).",
                            "PATCH", "/goals/\(goal.id)", ["ownerAgentId": agent.id])
                    }
                }
                .disabled(agent.id == goal.ownerAgentId)
            }
        } label: {
            Text(owner ?? "No owner")
                .font(.roach(size: 11))
                .foregroundStyle(owner == nil ? RoachPalette.muted : RoachPalette.text)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Owner of \(goal.title): \(owner ?? "nobody")")
    }

    private func goalDetail(_ goal: OrgDeskGoal) -> some View {
        let blocked = OrgGoalTree.subtree(of: goal.id, in: store.goals)
        let parents = store.goals.filter { !blocked.contains($0.id) }
        let original = Draft(
            title: goal.title, description: goal.description ?? "", level: goal.level,
            parent: goal.parentId ?? "", owner: goal.ownerAgentId ?? "")
        return VStack(alignment: .leading, spacing: 10) {
            RoachInlineField(title: "Title", value: $draft.title, placeholder: "What the goal is")
                .accessibilityIdentifier("org.goal.edit.title")
            Text("Description")
                .font(.roach(size: 11.5, weight: .semibold))
                .foregroundStyle(RoachPalette.text)
            TextEditor(text: $draft.description)
                .font(.roach(size: 12))
                .frame(height: 72)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: RoachMetrics.radius(10), style: .continuous).fill(
                        RoachPalette.panelRaised)
                )
                .accessibilityLabel("Description of \(goal.title)")
                .accessibilityIdentifier("org.goal.edit.description")
            HStack(alignment: .bottom, spacing: 12) {
                Picker("Level", selection: $draft.level) {
                    ForEach(OrgDeskWords.goalLevels, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .frame(width: 150)
                Picker("Under", selection: $draft.parent) {
                    Text("Nothing").tag("")
                    ForEach(parents) { Text($0.title).tag($0.id) }
                }
                .frame(width: 220)
                .help("A goal can't go under itself or one of its own sub-goals.")
                Picker("Owner", selection: $draft.owner) {
                    Text("Nobody").tag("")
                    ForEach(owners) { Text($0.name).tag($0.id) }
                }
                .frame(width: 190)
                Spacer()
                Button("Save") { save(goal, from: original) }
                    .buttonStyle(RoachPrimaryButtonStyle())
                    .disabled(draft == original || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("org.goal.edit.save")
            }
        }
        .padding(12)
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: RoachMetrics.radius(12), style: .continuous).fill(
                RoachPalette.shade.opacity(0.22)))
    }

    private func save(_ goal: OrgDeskGoal, from original: Draft) {
        var body: [String: Any] = [:]
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title != original.title { body["title"] = title }
        if draft.description != original.description {
            body["description"] = draft.description.isEmpty ? NSNull() : draft.description
        }
        if draft.level != original.level { body["level"] = draft.level }
        if draft.parent != original.parent { body["parentId"] = draft.parent.isEmpty ? NSNull() : draft.parent }
        if draft.owner != original.owner { body["ownerAgentId"] = draft.owner.isEmpty ? NSNull() : draft.owner }
        guard !body.isEmpty else { return }
        Task {
            await store.act(
                .goals, company: companyID, using: config, success: "Saved \(title).", "PATCH", "/goals/\(goal.id)",
                body)
            if store.errorMessage == nil { expanded = nil }
        }
    }
}
