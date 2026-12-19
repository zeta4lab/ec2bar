import AppKit
import EC2BarCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let monitor: InstanceMonitor

    @State private var editingTarget: EC2Target?
    @State private var isAddingTarget = false
    @State private var isShowingImport = false
    @State private var awsCLIPathInput = ""
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        TabView {
            instancesTab
                .tabItem {
                    Label("인스턴스", systemImage: "server.rack")
                }

            generalTab
                .tabItem {
                    Label("일반", systemImage: "gearshape")
                }

            AboutView(monitor: monitor)
                .tabItem {
                    Label("정보", systemImage: "info.circle")
                }
        }
        .frame(minWidth: 640, minHeight: 440)
        .onAppear {
            awsCLIPathInput = monitor.settings.awsCLIPath
            launchAtLogin = SMAppService.mainApp.status == .enabled
            monitor.refreshCLIResolution()
        }
        .sheet(isPresented: $isAddingTarget) {
            InstanceEditorSheet(mode: .add) { newTarget in
                monitor.addTarget(newTarget)
            }
        }
        .sheet(item: $editingTarget) { target in
            InstanceEditorSheet(mode: .edit(target)) { updated in
                monitor.updateTarget(updated)
            }
        }
        .sheet(isPresented: $isShowingImport) {
            AWSImportSheet(monitor: monitor)
        }
    }

    private var instancesTab: some View {
        VStack(spacing: 0) {
            if monitor.settings.targets.isEmpty {
                ContentUnavailableView {
                    Label("등록된 EC2 인스턴스가 없습니다", systemImage: "server.rack")
                } description: {
                    Text("~/.aws 프로필에서 EC2 인스턴스를 자동으로 불러오거나 직접 추가할 수 있습니다.")
                } actions: {
                    Button("AWS에서 불러오기…") {
                        isShowingImport = true
                    }
                    .buttonStyle(.borderedProminent)

                    Button("수동 추가") {
                        isAddingTarget = true
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(monitor.settings.targets) { target in
                        targetRow(target)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    isAddingTarget = true
                } label: {
                    Label("수동 추가", systemImage: "plus")
                }

                Button {
                    isShowingImport = true
                } label: {
                    Label("AWS에서 불러오기…", systemImage: "icloud.and.arrow.down")
                }
                .disabled(monitor.resolvedAWSCLI == nil)

                Spacer()

                if let err = monitor.lastSettingsError {
                    Text("⚠️ \(err)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }

                Button {
                    Task { await monitor.refreshAll() }
                } label: {
                    Label("새로고침", systemImage: "arrow.clockwise")
                }
                .disabled(monitor.enabledTargets.isEmpty || monitor.isRefreshing)
            }
            .padding(12)
        }
    }

    private func targetRow(_ target: EC2Target) -> some View {
        let rt = monitor.runtime(for: target)

        return HStack(spacing: 12) {
            Toggle(
                "",
                isOn: Binding(
                    get: { target.enabled },
                    set: { monitor.setTargetEnabled(id: target.id, enabled: $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)

            Text(target.enabled ? rt.symbol(checkReachability: target.checkSSHReachability) : "⏸️")
                .font(.title3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(target.displayName)
                        .font(.headline)
                    Text(target.instanceID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Text("profile: \(target.normalizedProfile ?? "default")")
                    if let region = target.normalizedRegion {
                        Text("region: \(region)")
                    }
                    Text(target.previewSSHCommand())
                        .font(.caption.monospaced())
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if target.enabled {
                    Text(rt.lastError.map { "⚠️ \($0)" } ?? rt.summary(checkReachability: target.checkSSHReachability))
                        .font(.caption)
                        .foregroundStyle(rt.lastError == nil ? Color.secondary : Color.red)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button("편집") {
                editingTarget = target
            }

            Button(role: .destructive) {
                monitor.deleteTarget(id: target.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("인스턴스 삭제")
        }
        .padding(.vertical, 4)
        .opacity(target.enabled ? 1.0 : 0.6)
    }

    private var generalTab: some View {
        Form {
            Section("AWS CLI") {
                HStack {
                    TextField("자동 탐색 (비워두기)", text: $awsCLIPathInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            monitor.updateAWSCLIPath(awsCLIPathInput)
                        }

                    Button("적용") {
                        monitor.updateAWSCLIPath(awsCLIPathInput)
                    }

                    Button("찾아보기…") {
                        chooseAWSCLI()
                    }
                }

                HStack(spacing: 8) {
                    if let resolved = monitor.resolvedAWSCLI {
                        Label("감지됨: \(resolved)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption.monospaced())
                    } else {
                        Label("aws CLI를 찾을 수 없습니다", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                    Spacer()
                    if !awsCLIPathInput.isEmpty {
                        Button("자동 탐색으로 초기화") {
                            awsCLIPathInput = ""
                            monitor.updateAWSCLIPath("")
                        }
                        .font(.caption)
                    }
                }
            }

            Section("시스템") {
                Toggle("로그인 시 자동으로 실행", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            if on {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
            }

            Section("설정 파일") {
                HStack {
                    Text(monitor.configFileURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Finder에서 보기") {
                        if FileManager.default.fileExists(atPath: monitor.configFileURL.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([monitor.configFileURL])
                        } else {
                            let dir = monitor.configFileURL.deletingLastPathComponent()
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(dir)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func chooseAWSCLI() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "aws CLI 실행 파일을 선택하세요"
        if panel.runModal() == .OK, let url = panel.url {
            awsCLIPathInput = url.path
            monitor.updateAWSCLIPath(url.path)
        }
    }
}
