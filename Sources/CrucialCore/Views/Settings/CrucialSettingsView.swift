import AppKit
import SwiftUI

/// Standard macOS Preferences / Settings window opened via Cmd-Comma.
public struct CrucialSettingsView: View {
    @Environment(PermissionsService.self) private var permissions
    @Environment(LocalLLMService.self) private var llm
    @Environment(SafetyTrashService.self) private var trashService
    @State private var copiedDiagnostics = false

    public init() {}

    public var body: some View {
        TabView {
            Form {
                Section("Permissions") {
                    LabeledContent("Full Disk Access") {
                        HStack(spacing: CrucialSpacing.sm) {
                            Text(permissions.hasFullDiskAccess ? "Granted" : "Not Granted")
                                .foregroundStyle(permissions.hasFullDiskAccess ? CrucialTheme.accentInk : CrucialTheme.starOchre)
                            Button("Open System Settings") {
                                permissions.openFullDiskAccessSettings()
                            }
                            Button("Recheck") {
                                permissions.checkPermissions()
                            }
                        }
                    }

                    LabeledContent("Authorized Folders") {
                        VStack(alignment: .trailing, spacing: CrucialSpacing.xs) {
                            Text("\(permissions.userAuthorizedFolders.count) custom folder(s)")
                                .foregroundStyle(CrucialTheme.textSecondary)
                            ForEach(permissions.userAuthorizedFolders, id: \.self) { folder in
                                HStack(spacing: CrucialSpacing.xs) {
                                    Text(folder.path)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Button("Remove") {
                                        permissions.removeAuthorizedFolder(folder)
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                }
                            }
                            Button("Authorize Folder...") {
                                _ = permissions.requestFolderAccess()
                            }
                        }
                    }
                }

                Section("Safety Guarantees") {
                    LabeledContent("Deletion Mode") {
                        Text("macOS Trash (Recoverable)")
                            .foregroundStyle(CrucialTheme.accentInk)
                    }
                    LabeledContent("Protected Symlinks") {
                        Text("Always Blocked")
                            .foregroundStyle(CrucialTheme.textSecondary)
                    }
                    LabeledContent("Session Trash Log") {
                        Text("\(trashService.history.count) recorded moves")
                            .monospacedDigit()
                            .foregroundStyle(CrucialTheme.textSecondary)
                    }
                    Button("Open Trash in Finder") {
                        trashService.openTrash()
                    }
                }

                Section("Local Diagnostics") {
                    LabeledContent("Recorded Events") {
                        Text("\(DiagnosticLogStore.shared.entries.count) in memory")
                            .monospacedDigit()
                            .foregroundStyle(CrucialTheme.textSecondary)
                    }
                    HStack {
                        Button(copiedDiagnostics ? "Copied Diagnostics" : "Copy Diagnostics") {
                            let report = DiagnosticLogStore.shared.exportText()
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report, forType: .string)
                            copiedDiagnostics = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedDiagnostics = false
                            }
                        }
                        Button("Clear Log") {
                            DiagnosticLogStore.shared.clear()
                            copiedDiagnostics = false
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("General", systemImage: "gearshape")
            }

            Form {
                Section("Offline Model Runtime") {
                    LabeledContent("Status") {
                        Text(llm.statusSummary)
                            .foregroundStyle(llm.isModelReady ? CrucialTheme.accentInk : (llm.lastErrorMessage == nil ? CrucialTheme.textSecondary : CrucialTheme.starOchre))
                    }
                    if let error = llm.lastErrorMessage {
                        LabeledContent("Last Error") {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(CrucialTheme.starOchre)
                                .lineLimit(3)
                        }
                    }
                    LabeledContent("llama-cli Binary") {
                        Text(llm.binPath.isEmpty ? "Not bundled or found in Application Support" : llm.binPath)
                            .font(.caption.monospaced())
                            .lineLimit(2)
                    }
                    LabeledContent("GGUF Weights") {
                        Text(llm.modelPath.isEmpty ? "Not installed" : llm.modelPath)
                            .font(.caption.monospaced())
                            .lineLimit(2)
                    }
                    HStack {
                        Button("Recheck Model Paths") {
                            llm.checkModelStatus()
                        }
                        Button("Clear Conversation Memory") {
                            llm.clearConversationHistory()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem {
                Label("Assistant", systemImage: "cpu")
            }
        }
        .frame(width: 520, height: 420)
        .onAppear {
            permissions.checkPermissions()
            llm.checkModelStatus()
        }
    }
}
