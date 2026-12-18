import EC2BarCore
import SwiftUI

struct InstanceEditorSheet: View {
    enum Mode {
        case add
        case edit(EC2Target)

        var title: String {
            switch self {
            case .add: "EC2 인스턴스 추가"
            case .edit: "EC2 인스턴스 편집"
            }
        }
    }

    let mode: Mode
    let onSave: (EC2Target) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var instanceID: String
    @State private var awsProfile: String
    @State private var region: String
    @State private var sshHostMode: SSHHostMode
    @State private var sshHost: String
    @State private var sshUser: String
    @State private var sshPortText: String
    @State private var checkSSHReachability: Bool
    @State private var enabled: Bool

    private let existingID: UUID
    private let discoveredProfiles: [AWSProfileInfo]

    init(mode: Mode, onSave: @escaping (EC2Target) -> Void) {
        self.mode = mode
        self.onSave = onSave
        self.discoveredProfiles = AWSProfileDiscovery.discover()

        switch mode {
        case .add:
            self.existingID = UUID()
            _name = State(initialValue: "")
            _instanceID = State(initialValue: "")
            _awsProfile = State(initialValue: "")
            _region = State(initialValue: "")
            _sshHostMode = State(initialValue: .publicIP)
            _sshHost = State(initialValue: "")
            _sshUser = State(initialValue: "")
            _sshPortText = State(initialValue: "22")
            _checkSSHReachability = State(initialValue: true)
            _enabled = State(initialValue: true)
        case .edit(let target):
            self.existingID = target.id
            _name = State(initialValue: target.name)
            _instanceID = State(initialValue: target.instanceID)
            _awsProfile = State(initialValue: target.awsProfile)
            _region = State(initialValue: target.region)
            _sshHostMode = State(initialValue: target.sshHostMode)
            _sshHost = State(initialValue: target.sshHost)
            _sshUser = State(initialValue: target.sshUser)
            _sshPortText = State(initialValue: String(target.sshPort))
            _checkSSHReachability = State(initialValue: target.checkSSHReachability)
            _enabled = State(initialValue: target.enabled)
        }
    }

    private var parsedPort: UInt16? {
        UInt16(sshPortText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var trimmedInstanceID: String {
        instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValid: Bool {
        guard !trimmedInstanceID.isEmpty, parsedPort != nil, parsedPort != 0 else { return false }
        if sshHostMode == .manual && sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return true
    }

    private var draftTarget: EC2Target {
        EC2Target(
            id: existingID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            instanceID: trimmedInstanceID,
            awsProfile: awsProfile.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines),
            sshHostMode: sshHostMode,
            sshHost: sshHost.trimmingCharacters(in: .whitespacesAndNewlines),
            sshUser: sshUser.trimmingCharacters(in: .whitespacesAndNewlines),
            sshPort: parsedPort ?? 22,
            checkSSHReachability: checkSSHReachability,
            enabled: enabled
        )
    }

    private var profileRegionHint: String {
        let key = awsProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        let lookup = key.isEmpty ? "default" : key
        if let region = discoveredProfiles.first(where: { $0.name == lookup })?.region {
            return "프로필 기본값 (\(region))"
        }
        return "프로필 기본값 사용 (예: ap-northeast-2)"
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("EC2 인스턴스") {
                    TextField("표시 이름 (예: prod-bastion)", text: $name)
                    TextField("Instance ID (예: i-0123456789abcdef0)", text: $instanceID)
                        .font(.body.monospaced())

                    if !trimmedInstanceID.isEmpty && !trimmedInstanceID.hasPrefix("i-") {
                        Text("EC2 Instance ID는 보통 'i-'로 시작합니다.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack {
                        TextField("AWS 프로필 (비우면 default)", text: $awsProfile)
                        if !discoveredProfiles.isEmpty {
                            Menu("프로필 선택") {
                                Button("(default)") { awsProfile = "" }
                                Divider()
                                ForEach(discoveredProfiles) { profile in
                                    Button(profile.region.map { "\(profile.name) (\($0))" } ?? profile.name) {
                                        awsProfile = profile.name == "default" ? "" : profile.name
                                    }
                                }
                            }
                            .fixedSize()
                        }
                    }

                    TextField("리전 (선택)", text: $region, prompt: Text(profileRegionHint))
                }

                Section("SSH 접속") {
                    Picker("호스트 방식", selection: $sshHostMode) {
                        ForEach(SSHHostMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if sshHostMode == .manual {
                        TextField("호스트 / ~/.ssh/config 별칭", text: $sshHost)
                    }

                    TextField("SSH 사용자명 (선택, 예: ubuntu / ec2-user)", text: $sshUser)
                    TextField("SSH 포트", text: $sshPortText)
                        .frame(width: 120)

                    Toggle("실행 중일 때 SSH 포트 도달 여부 확인 (TCP)", isOn: $checkSSHReachability)

                    LabeledContent("명령 미리보기") {
                        Text(draftTarget.previewSSHCommand())
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Toggle("활성화", isOn: $enabled)
                Spacer()
                Button("취소") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("저장") {
                    onSave(draftTarget)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!isValid)
            }
            .padding(12)
        }
        .frame(width: 500, height: 480)
        .navigationTitle(mode.title)
    }
}
