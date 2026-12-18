import EC2BarCore
import SwiftUI

struct AWSImportSheet: View {
    let monitor: InstanceMonitor
    @Environment(\.dismiss) private var dismiss

    @State private var selectedProfile = ""
    @State private var region = ""
    @State private var sshHostMode: SSHHostMode = .publicIP
    @State private var sshUser = ""

    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var snapshots: [InstanceSnapshot] = []
    @State private var selectedIDs: Set<String> = []
    @State private var hasLoaded = false

    private let profiles: [AWSProfileInfo]

    init(monitor: InstanceMonitor) {
        self.monitor = monitor
        let discovered = AWSProfileDiscovery.discover()
        self.profiles = discovered
        if let first = discovered.first, first.name != "default" {
            _selectedProfile = State(initialValue: first.name)
        }
    }

    private var existingInstanceIDs: Set<String> {
        Set(monitor.settings.targets.map(\.instanceID))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("AWS에서 EC2 인스턴스 불러오기")
                    .font(.headline)

                HStack(spacing: 10) {
                    if profiles.isEmpty {
                        TextField("AWS 프로필 (비우면 default)", text: $selectedProfile)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        Picker("프로필", selection: $selectedProfile) {
                            Text("default").tag("")
                            ForEach(profiles.filter { $0.name != "default" }) { profile in
                                Text(profile.region.map { "\(profile.name) (\($0))" } ?? profile.name)
                                    .tag(profile.name)
                            }
                        }
                        .frame(maxWidth: 240)
                    }

                    TextField("리전 (선택)", text: $region)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)

                    Button("불러오기") {
                        Task { await loadInstances() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading)
                }

                HStack(spacing: 12) {
                    Picker("기본 SSH 호스트", selection: $sshHostMode) {
                        ForEach(SSHHostMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .frame(maxWidth: 270)

                    TextField("기본 SSH 사용자 (선택)", text: $sshUser)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(14)

            Divider()

            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("EC2 인스턴스 목록을 불러오는 중…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    ContentUnavailableView {
                        Label("불러오기 실패", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasLoaded {
                    ContentUnavailableView {
                        Label("프로필을 선택하고 불러오기를 누르세요", systemImage: "icloud.and.arrow.down")
                    } description: {
                        Text("선택한 AWS 프로필의 EC2 인스턴스 목록을 가져옵니다.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if snapshots.isEmpty {
                    ContentUnavailableView {
                        Label("인스턴스가 없습니다", systemImage: "tray")
                    } description: {
                        Text("해당 프로필/리전에 활성 또는 정지된 EC2 인스턴스가 없습니다.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(snapshots, id: \.instanceID) { snap in
                        snapshotRow(snap)
                    }
                    .listStyle(.inset)
                }
            }

            Divider()

            HStack {
                Text("\(selectedIDs.count)개 선택됨")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("취소") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("선택한 인스턴스 추가") {
                    importSelected()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIDs.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 600, height: 480)
    }

    private func snapshotRow(_ snap: InstanceSnapshot) -> some View {
        let alreadyAdded = existingInstanceIDs.contains(snap.instanceID)
        let isSelected = selectedIDs.contains(snap.instanceID)

        return HStack(spacing: 10) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isSelected },
                    set: { on in
                        if on { selectedIDs.insert(snap.instanceID) }
                        else { selectedIDs.remove(snap.instanceID) }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(alreadyAdded)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snap.name ?? snap.instanceID)
                        .font(.headline)
                    Text(snap.instanceID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if alreadyAdded {
                        Text("등록됨")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.secondary.opacity(0.2), in: Capsule())
                    }
                }

                HStack(spacing: 8) {
                    Text(snap.state.rawValue)
                    if let type = snap.instanceType {
                        Text(type)
                    }
                    if let az = snap.availabilityZone {
                        Text(az)
                    }
                    if let ip = snap.publicIP {
                        Text("pub: \(ip)")
                    } else if let pip = snap.privateIP {
                        Text("priv: \(pip)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 2)
        .opacity(alreadyAdded ? 0.55 : 1.0)
    }

    private func loadInstances() async {
        isLoading = true
        errorMessage = nil
        selectedIDs.removeAll()
        defer {
            isLoading = false
            hasLoaded = true
        }

        do {
            let trimmedProfile = selectedProfile.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines)
            snapshots = try await monitor.listAWSInstances(
                profile: trimmedProfile.isEmpty ? nil : trimmedProfile,
                region: trimmedRegion.isEmpty ? nil : trimmedRegion
            )
        } catch {
            snapshots = []
            errorMessage = error.localizedDescription
        }
    }

    private func importSelected() {
        let trimmedProfile = selectedProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)

        let targets: [EC2Target] = snapshots
            .filter { selectedIDs.contains($0.instanceID) }
            .map { snap in
                let defaultManualHost = snap.name ?? snap.publicIP ?? snap.privateIP ?? ""
                return EC2Target(
                    name: snap.name ?? snap.instanceID,
                    instanceID: snap.instanceID,
                    awsProfile: trimmedProfile,
                    region: trimmedRegion,
                    sshHostMode: sshHostMode,
                    sshHost: sshHostMode == .manual ? defaultManualHost : "",
                    sshUser: trimmedUser,
                    sshPort: 22,
                    checkSSHReachability: true,
                    enabled: true
                )
            }

        monitor.importTargets(targets)
    }
}
