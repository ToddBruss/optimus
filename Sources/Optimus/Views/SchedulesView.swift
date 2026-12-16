import SwiftUI

struct SchedulesView: View {
    @EnvironmentObject var store: AppStore
    @State private var editing: Schedule?
    @State private var pendingDelete: Schedule?

    var body: some View {
        Group {
            if store.schedules.isEmpty {
                EmptyState(symbol: "calendar.badge.clock", title: "No schedules",
                           message: "A schedule starts the same task again and again — a nightly dependency check, an hourly triage of new issues. They run whenever Optimus is open, including from the menu bar.")
            } else {
                List {
                    ForEach(store.schedules) { schedule in
                        ScheduleRow(schedule: schedule,
                                    onEdit: { editing = schedule },
                                    onDelete: { pendingDelete = schedule })
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Schedules")
        .navigationSubtitle("Tasks that start themselves")
        .toolbar {
            ToolbarItem {
                Button {
                    if let project = store.sortedProjects.first {
                        editing = Schedule(projectID: project.id, name: "", prompt: "",
                                           nextRun: Date().addingTimeInterval(3600))
                    }
                } label: {
                    Label("New Schedule", systemImage: "plus")
                }
                .help("Create a schedule")
            }
        }
        .sheet(item: $editing) { schedule in
            ScheduleEditor(schedule: schedule)
        }
        .confirmationDialog(
            "Delete the schedule “\(pendingDelete?.name ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("Delete Schedule", role: .destructive) {
                if let schedule = pendingDelete { store.schedules.removeAll { $0.id == schedule.id } }
                pendingDelete = nil
            }
        } message: {
            Text("Tasks it already started are kept.")
        }
    }
}

struct ScheduleRow: View {
    @EnvironmentObject var store: AppStore
    let schedule: Schedule
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(
                get: { schedule.enabled },
                set: { enabled in
                    guard let i = store.schedules.firstIndex(where: { $0.id == schedule.id }) else { return }
                    store.schedules[i].enabled = enabled
                    if enabled {
                        store.schedules[i].nextRun =
                            Date().addingTimeInterval(Double(schedule.intervalMinutes) * 60)
                    }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 3) {
                Text(schedule.name).fontWeight(.medium)
                Text(schedule.prompt)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(store.project(schedule.projectID)?.name ?? "Missing project")
                    Text("· \(formatInterval(minutes: schedule.intervalMinutes))")
                    if schedule.continuous { Text("· continuous") }
                    if schedule.enabled {
                        Text("· next \(schedule.nextRun.formatted(date: Calendar.current.isDateInToday(schedule.nextRun) ? .omitted : .abbreviated, time: .shortened))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }

            Spacer()

            Button("Run Now") { store.runNow(schedule.id) }
            Button(action: onEdit) { Image(systemName: "pencil") }
                .help("Edit")
            Button(action: onDelete) { Image(systemName: "trash") }
                .help("Delete")
        }
        .padding(.vertical, 5)
    }
}

struct ScheduleEditor: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var schedule: Schedule
    @State private var amount = 1
    @State private var unit = 60

    private var isNew: Bool { !store.schedules.contains { $0.id == schedule.id } }
    private var isValid: Bool {
        !schedule.name.trimmingCharacters(in: .whitespaces).isEmpty
            && !schedule.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Schedule" : "Edit Schedule").font(.title3.weight(.semibold))

            Form {
                TextField("Name", text: $schedule.name, prompt: Text("Nightly dependency check"))
                Picker("Project", selection: $schedule.projectID) {
                    ForEach(store.sortedProjects) { Text($0.name).tag($0.id) }
                }
                HStack {
                    Stepper("Every \(amount)", value: $amount, in: 1...999)
                    Picker("", selection: $unit) {
                        Text(amount == 1 ? "minute" : "minutes").tag(1)
                        Text(amount == 1 ? "hour" : "hours").tag(60)
                        Text(amount == 1 ? "day" : "days").tag(1440)
                    }
                    .labelsHidden()
                    .frame(width: 110)
                }
                Toggle("Keep going until it's done", isOn: $schedule.continuous)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Prompt").font(.callout)
                TextEditor(text: $schedule.prompt)
                    .font(.body)
                    .frame(height: 120)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
                Text("Each run uses the project's last-used permissions and model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(isNew ? "Create" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            let minutes = schedule.intervalMinutes
            if minutes % 1440 == 0 { unit = 1440 } else if minutes % 60 == 0 { unit = 60 } else { unit = 1 }
            amount = max(1, minutes / unit)
        }
    }

    private func save() {
        schedule.intervalMinutes = amount * unit
        schedule.name = schedule.name.trimmingCharacters(in: .whitespaces)
        if let i = store.schedules.firstIndex(where: { $0.id == schedule.id }) {
            if store.schedules[i].intervalMinutes != schedule.intervalMinutes {
                schedule.nextRun = Date().addingTimeInterval(Double(schedule.intervalMinutes) * 60)
            }
            store.schedules[i] = schedule
        } else {
            schedule.nextRun = Date().addingTimeInterval(Double(schedule.intervalMinutes) * 60)
            store.schedules.append(schedule)
        }
        dismiss()
    }
}
