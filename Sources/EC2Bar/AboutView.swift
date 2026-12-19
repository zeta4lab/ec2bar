import AppKit
import EC2BarCore
import SwiftUI

struct AboutView: View {
    let monitor: InstanceMonitor

    private var installedCLIPath: String {
        let defaultSymlink = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/ec2bar")
        if FileManager.default.isExecutableFile(atPath: defaultSymlink) {
            return defaultSymlink
        }
        return Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/ec2bar-cli")
            .path
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.7)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 64, height: 64)
                    Image(systemName: "server.rack")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AppMetadata.name)
                        .font(.title.bold())
                    Text("v\(AppMetadata.version)")
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(AppMetadata.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                infoRow("제작자", value: "\(AppMetadata.author) (\(AppMetadata.organization))")
                infoRow("라이선스", value: AppMetadata.license)
                infoRow("AWS CLI", value: monitor.resolvedAWSCLI ?? "찾지 못함", monospaced: true)
                infoRow("ec2bar CLI", value: installedCLIPath, monospaced: true)
                infoRow("설정 파일", value: monitor.configFileURL.path, monospaced: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 12) {
                if let webURL = URL(string: AppMetadata.websiteURL) {
                    Link(destination: webURL) {
                        Label("zeta4.net", systemImage: "globe")
                    }
                    .buttonStyle(.bordered)
                }

                if let repoURL = URL(string: AppMetadata.repositoryURL) {
                    Link(destination: repoURL) {
                        Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Text(AppMetadata.copyright)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(24)
        .frame(width: 440)
    }

    private func infoRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .trailing)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
