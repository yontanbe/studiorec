import SwiftUI

// MARK: - Switcher (sidebar)

/// Compact project menu: current project name, list of projects with counts, "New project" and "Manage…".
/// Owns its manager sheet, so wiring is a single line.
struct ProjectSwitcher: View {
    @ObservedObject var store: ProjectStore = .shared
    @ObservedObject var library: Library
    @State private var showManager = false
    @State private var showNew = false
    @State private var newName = ""

    @State private var showPopover = false

    var body: some View {
        Button { showPopover.toggle() } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: store.current?.icon ?? "tray.full")
                    .foregroundStyle(store.current.map { ProjectStyle.color($0.color) } ?? Theme.textSecondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(tr("פרויקט", "Project")).font(Theme.Typo.micro).foregroundStyle(Theme.textTertiary)
                    Text(store.currentName).font(Theme.Typo.subheading).foregroundStyle(Theme.textPrimary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, Theme.Space.sm + 2)
            .padding(.vertical, Theme.Space.sm - 1)
            .srSurface(radius: Theme.Radius.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("פרויקט נוכחי: ", "Current project: ") + store.currentName)
        .popover(isPresented: $showPopover, arrowEdge: .bottom) { popoverContent }
        .sheet(isPresented: $showManager) { ProjectManagerSheet(library: library) }
        .sheet(isPresented: $showNew) {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text(tr("פרויקט חדש", "New project")).font(Theme.Typo.title)
                TextField(tr("שם הפרויקט", "Project name"), text: $newName)
                    .textFieldStyle(.plain).srField().onSubmit(createNew)
                HStack {
                    Spacer()
                    Button(tr("ביטול", "Cancel")) { showNew = false }.buttonStyle(.srGhost)
                    Button(tr("צור", "Create"), action: createNew).buttonStyle(.srPrimary)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(Theme.Space.xl)
            .frame(width: 340)
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            row(icon: "tray.full", color: Theme.textSecondary, title: tr("כל ההקלטות", "All recordings"),
                count: library.sessions.count, selected: store.isAll) { store.select(ProjectStore.allID) }
            Divider().padding(.vertical, 4)
            ForEach(store.projects) { project in
                row(icon: project.icon, color: ProjectStyle.color(project.color), title: project.name,
                    count: store.count(in: project.id, from: library.sessions), selected: store.currentID == project.id) {
                    store.select(project.id)
                }
            }
            Divider().padding(.vertical, 4)
            row(icon: "plus", color: Theme.textSecondary, title: tr("פרויקט חדש…", "New project…"), count: nil, selected: false) {
                showPopover = false; newName = ""; showNew = true
            }
            row(icon: "slider.horizontal.3", color: Theme.textSecondary, title: tr("ניהול פרויקטים…", "Manage projects…"), count: nil, selected: false) {
                showPopover = false; showManager = true
            }
        }
        .padding(Theme.Space.sm)
        .frame(width: 240)
    }

    private func row(icon: String, color: Color, title: String, count: Int?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            if count != nil { showPopover = false }
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: icon).foregroundStyle(color).frame(width: 18)
                Text(title).font(Theme.Typo.body).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(Theme.Typo.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary) }
                if selected { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent) }
            }
            .padding(.horizontal, Theme.Space.sm).padding(.vertical, 6)
            .contentShape(Rectangle())
            .srHoverHighlight(active: selected)
        }
        .buttonStyle(.plain)
    }

    private func createNew() {
        store.create(name: newName)
        showNew = false
    }
}

// MARK: - Manager sheet

struct ProjectManagerSheet: View {
    @ObservedObject var store: ProjectStore = .shared
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDelete: Project?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(tr("פרויקטים", "Projects")).font(Theme.Typo.title)
                Spacer()
                Button { store.create(name: "") } label: { Label(tr("פרויקט חדש", "New project"), systemImage: "plus") }
                    .buttonStyle(.sr(.secondary, size: .small))
            }
            if store.recoveredFromCorruption {
                Label(tr("קובץ הפרויקטים היה פגום ושוחזר. עותק נשמר לצד הקובץ. ההקלטות לא נפגעו.",
                         "The projects file was unreadable and was reset. A backup copy was kept. Your recordings are untouched."),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.Typo.caption).foregroundStyle(Theme.warning)
            }
            ScrollView {
                VStack(spacing: Theme.Space.sm) {
                    ForEach(store.projects) { project in
                        ProjectRow(store: store, project: project, count: store.count(in: project.id, from: library.sessions)) {
                            pendingDelete = project
                        }
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 380)
            Text(tr("מחיקת פרויקט לא מוחקת הקלטות. הן נשארות ב\"כל ההקלטות\".",
                    "Deleting a project never deletes recordings. They stay in \"All recordings\"."))
                .font(Theme.Typo.caption).foregroundStyle(Theme.textSecondary)
            HStack { Spacer(); Button(tr("סיום", "Done")) { dismiss() }.buttonStyle(.srPrimary).keyboardShortcut(.defaultAction) }
        }
        .padding(Theme.Space.xl)
        .frame(width: 460)
        .confirmationDialog(tr("למחוק את הפרויקט?", "Delete this project?"), isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { project in
            Button(tr("מחק פרויקט (ההקלטות נשארות)", "Delete project (recordings stay)"), role: .destructive) { store.delete(project.id) }
            Button(tr("ביטול", "Cancel"), role: .cancel) {}
        } message: { project in
            Text(project.name)
        }
    }
}

private struct ProjectRow: View {
    @ObservedObject var store: ProjectStore
    let project: Project
    let count: Int
    let onDelete: () -> Void
    @State private var name = ""

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Menu {
                ForEach(ProjectStyle.icons, id: \.self) { icon in
                    Button { store.setStyle(project.id, icon: icon) } label: { Label(icon, systemImage: icon) }
                }
                Divider()
                ForEach(ProjectStyle.colors, id: \.key) { c in
                    Button(c.key.capitalized) { store.setStyle(project.id, color: c.key) }
                }
            } label: {
                Image(systemName: project.icon).foregroundStyle(ProjectStyle.color(project.color)).frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(tr("סגנון פרויקט", "Project style"))

            TextField(tr("שם", "Name"), text: $name)
                .textFieldStyle(.plain)
                .font(Theme.Typo.bodyMedium)
                .onSubmit { store.rename(project.id, to: name) }
                .onChange(of: name) { _, v in if v != project.name, !v.trimmingCharacters(in: .whitespaces).isEmpty { store.rename(project.id, to: v) } }
            Text("\(count)").font(Theme.Typo.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            if store.currentID == project.id {
                SRBadge(tr("נוכחי", "Current"))
            } else {
                Button(tr("בחר", "Use")) { store.select(project.id) }.buttonStyle(.sr(.ghost, size: .small))
            }
            Button(action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.srIcon(size: 24))
                .accessibilityLabel(tr("מחק פרויקט", "Delete project"))
        }
        .padding(Theme.Space.sm)
        .srSurface(radius: Theme.Radius.sm)
        .onAppear { name = project.name }
    }
}

// MARK: - Context menu helper

/// "Move to project" submenu for a recording. Put it inside `.contextMenu { ... }`.
struct MoveToProjectMenu: View {
    @ObservedObject var store: ProjectStore = .shared
    let session: RecSession

    var body: some View {
        let current = store.projectID(for: session.projectKey)
        Menu {
            ForEach(store.projects) { project in
                Button { store.move(session.projectKey, to: project.id) } label: {
                    Label(project.name, systemImage: current == project.id ? "checkmark" : project.icon)
                }
            }
            if current != nil {
                Divider()
                Button { store.move(session.projectKey, to: nil) } label: {
                    Label(tr("הסר מהפרויקט", "Remove from project"), systemImage: "minus.circle")
                }
            }
        } label: {
            Label(tr("העבר לפרויקט…", "Move to project…"), systemImage: "folder.badge.plus")
        }
    }
}
