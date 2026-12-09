import EveryFileCore
import SwiftUI

struct SettingsView: View {
    @Bindable var appState: AppState
    @State private var newOmission: String = ""

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }

            volumesTab
                .tabItem { Label("Folders & Drives", systemImage: "externaldrive") }

            omissionsTab
                .tabItem { Label("Omissions", systemImage: "eye.slash") }

            AboutEveryFileView()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 500, height: 340)
    }

    private var generalTab: some View {
        Form {
            Toggle("Launch at Login", isOn: Binding(
                get: { appState.launchAtLogin },
                set: { appState.setLaunchAtLogin($0) }
            ))
            LabeledContent("Main Window Hotkey", value: "⌥ Option + Space")
            LabeledContent("Quick-Find HUD Hotkey", value: "⌘ + ⌥ + Space")
            LabeledContent("Privacy", value: "App Sandboxed • Zero Network")
        }
        .formStyle(.grouped)
    }

    private var volumesTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            List(appState.indexManager.volumes) { vol in
                HStack {
                    Image(systemName: vol.isOnline ? "internaldrive" : "externaldrive.badge.xmark")
                        .foregroundStyle(vol.isOnline ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading) {
                        Text(vol.name).font(.headline)
                        Text(vol.rootPath).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(vol.entryCount.formatted()) items")
                        .font(.caption)
                        .monospacedDigit()
                }
            }

            HStack {
                Button("Add Folder / Drive…") {
                    appState.addSandboxedFolder()
                }
                Spacer()
                Button("Rescan All") {
                    appState.rescanAll()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
        }
    }

    private var omissionsTab: some View {
        Form {
            Section("One-Click Dev Presets (Hide from Results without Dropping Index)") {
                ForEach(IndexManager.defaultDevOmissionPresets, id: \.self) { preset in
                    Toggle(preset, isOn: Binding(
                        get: { appState.enabledOmissionPresets.contains(preset) },
                        set: { enabled in
                            if enabled {
                                appState.enabledOmissionPresets.insert(preset)
                            } else {
                                appState.enabledOmissionPresets.remove(preset)
                            }
                            appState.syncOmissions()
                        }
                    ))
                }
            }
            Section("Custom Omission Folder Names") {
                HStack {
                    TextField("e.g. target, dist, .venv", text: $newOmission)
                    Button("Add") {
                        let trimmed = newOmission.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        appState.customOmissions.append(trimmed)
                        newOmission = ""
                        appState.syncOmissions()
                    }
                }
                ForEach(appState.customOmissions, id: \.self) { item in
                    HStack {
                        Text(item)
                        Spacer()
                        Button(role: .destructive) {
                            appState.customOmissions.removeAll { $0 == item }
                            appState.syncOmissions()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
