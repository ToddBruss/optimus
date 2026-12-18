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
                        var schedule = Schedule(projectID: project.id, name: "", prompt: "",
                                                nextRun: Date().addingTimeInterval(3600))
                        schedule.permissionMode = Preferences.permissionMode
                        schedule.model = Preferences.model
                        schedule.effort = Preferences.effort
                        editing = schedule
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
        .onAppear {
            // Development aid: OPTIMUS_SNAPSHOT_EDITOR opens the first schedule for a picture.
            if ProcessInfo.processInfo.environment["OPTIMUS_SNAPSHOT_EDITOR"] != nil { editing = store.schedules.first }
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
                    if enabled { store.schedules[i].nextRun = schedule.next(after: Date()) }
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
                    Text("· \(schedule.cadence)")
                    if let mode = schedule.permissionMode { Text("· \(mode.label)") }
                    if schedule.continuous { Text("· continuous") }
                    if schedule.isolate == true { Text("· own copy") }
                    if schedule.enabled { Text("· next \(formatWhen(schedule.nextRun))") }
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
    /// Runs at a time of day, rather than every so often.
    @State private var timed = false
    @State private var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var days: Set<Int> = []
    @State private var mode: PermissionMode = .acceptEdits
    @State private var model = ""
    @State private var effort = ""
    @State private var passes = 10
    @State private var budgetText = ""
    @State private var isolate = false
    @State private var inRepository = false

    private var isNew: Bool { !store.schedules.contains { $0.id == schedule.id } }
    private var isValid: Bool {
        !schedule.name.trimmingCharacters(in: .whitespaces).isEmpty
            && !schedule.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Weekday numbers in the order the week runs here.
    private var week: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New Schedule" : "Edit Schedule").font(.title3.weight(.semibold))

            Form {
                // The label keeps the form's size; only what is typed is larger.
                LabeledContent("Name") {
                    TextField("Name", text: $schedule.name, prompt: Text("Nightly dependency check"))
                        .labelsHidden()
                        .font(.input)
                }
                Picker("Project", selection: $schedule.projectID) {
                    ForEach(store.sortedProjects) { Text($0.name).tag($0.id) }
                }
                Picker("Runs", selection: $timed) {
                    Text("Every so often").tag(false)
                    Text("At a set time").tag(true)
                }
                .pickerStyle(.segmented)
                if timed {
                    DatePicker("At", selection: $time, displayedComponents: .hourAndMinute)
                    LabeledContent("On") {
                        HStack(spacing: 4) {
                            ForEach(week, id: \.self) { day in
                                Toggle(Calendar.current.veryShortWeekdaySymbols[day - 1], isOn: Binding(
                                    get: { days.contains(day) },
                                    set: { on in if on { days.insert(day) } else { days.remove(day) } }))
                                    .toggleStyle(.button)
                                    .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
                            }
                            Text(days.isEmpty || days.count == 7 ? "every day" : "")
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                        }
                    }
                } else {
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
                }
                Picker("Permissions", selection: $mode) {
                    ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
                }
                Picker("Model", selection: $model) {
                    ForEach(modelChoices, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Effort", selection: $effort) {
                    ForEach(Effort.choices, id: \.id) { Text($0.label).tag($0.id) }
                }
                Toggle("Keep going until it's done", isOn: $schedule.continuous)
                if schedule.continuous {
                    Stepper("Stop after \(passes) passes", value: $passes, in: 2...500)
                    LabeledContent("Spend limit (USD)") {
                        TextField("Spend limit (USD)", text: $budgetText, prompt: Text("none"))
                            .labelsHidden()
                            .font(.input)
                    }
                }
                if inRepository {
                    Toggle("Work in a copy of the project", isOn: $isolate)
                }
                Picker("Finished runs", selection: $schedule.keepRuns) {
                    Text("Keep all in the project").tag(Int?.none)
                    Text("Keep the latest, archive the rest").tag(Int?.some(1))
                    Text("Keep the latest 3").tag(Int?.some(3))
                    Text("Keep the latest 10").tag(Int?.some(10))
                    Text("Archive each as it finishes").tag(Int?.some(0))
                }
                .help("Runs that fail or need you always stay in the project")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Prompt").font(.callout)
                TextEditor(text: $schedule.prompt)
                    .font(.input)
                    .frame(height: 120)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
                Text(mode == .bypassPermissions
                     ? "Every run does whatever it decides to, unchecked and with nobody watching."
                     : "Each run starts a new task with these settings. Changing a setting on another task doesn't change them.")
                    .font(.caption)
                    .foregroundStyle(mode == .bypassPermissions ? Color.orange : Color.secondary)
                if timed {
                    Text("If Optimus isn't open at that time, the run starts the next time it opens.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
        .frame(width: 500)
        .onAppear {
            let minutes = schedule.intervalMinutes
            if minutes % 1440 == 0 { unit = 1440 } else if minutes % 60 == 0 { unit = 60 } else { unit = 1 }
            amount = max(1, minutes / unit)
            if let minutes = schedule.timeOfDay {
                timed = true
                time = Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? time
            }
            days = Set(schedule.weekdays ?? [])
            let project = store.project(schedule.projectID)
            mode = schedule.permissionMode ?? project?.defaultPermissionMode ?? .acceptEdits
            model = schedule.model ?? project?.defaultModel ?? ""
            effort = schedule.effort ?? project?.defaultEffort ?? ""
            passes = schedule.maxIterations ?? 10
            budgetText = schedule.budgetUSD.map { String(format: "%.2f", $0) } ?? ""
            isolate = schedule.isolate ?? false
        }
        .task(id: schedule.projectID) {
            let path = store.project(schedule.projectID)?.path
            inRepository = await Task.detached { path.map { Git.location(of: $0) != nil } ?? false }.value
        }
    }

    private func save() {
        schedule.intervalMinutes = amount * unit
        schedule.name = schedule.name.trimmingCharacters(in: .whitespaces)
        if timed {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
            schedule.timeOfDay = (parts.hour ?? 9) * 60 + (parts.minute ?? 0)
            schedule.weekdays = days.isEmpty || days.count == 7 ? nil : days.sorted()
        } else {
            schedule.timeOfDay = nil
            schedule.weekdays = nil
        }
        schedule.permissionMode = mode
        schedule.model = model
        schedule.effort = effort
        schedule.maxIterations = schedule.continuous ? passes : nil
        let budget = Double(budgetText.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespaces))
        schedule.budgetUSD = schedule.continuous ? budget.flatMap { $0 > 0 ? $0 : nil } : nil
        schedule.isolate = isolate && inRepository ? true : nil
        if let i = store.schedules.firstIndex(where: { $0.id == schedule.id }) {
            let old = store.schedules[i]
            // Only a change to when it runs moves the next run.
            if old.intervalMinutes != schedule.intervalMinutes || old.timeOfDay != schedule.timeOfDay
                || old.weekdays != schedule.weekdays {
                schedule.nextRun = schedule.next(after: Date())
            }
            store.schedules[i] = schedule
        } else {
            schedule.nextRun = schedule.next(after: Date())
            store.schedules.append(schedule)
        }
        dismiss()
    }
}
