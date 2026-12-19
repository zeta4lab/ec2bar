import AppKit
import EC2BarCore
import ServiceManagement
import SwiftUI

struct MenuContentView: View {
    let monitor: InstanceMonitor
    @Environment(\.openWindow) private var openWindow
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Group {
            if monitor.resolvedAWSCLI == nil {
                Text("⚠️ aws CLI를 찾을 수 없습니다")
                Button("설정에서 aws CLI 경로 지정…") {
                    openSettingsWindow()
                }
                Divider()
            }

            let active = monitor.enabledTargets
            if active.isEmpty {
                Text("등록된 EC2 인스턴스가 없습니다")
                Button("인스턴스 추가…") {
                    openSettingsWindow()
                }
            } else if active.count == 1, let target = active.first {
                singleTargetSection(target)
            } else {
                ForEach(active) { target in
                    multiTargetSubmenu(target)
                }
            }

            Divider()

            costExplorerMenuSection

            Divider()

            Button("지금 새로고침") {
                Task { await monitor.refreshAll() }
            }
            .keyboardShortcut("r")
            .disabled(monitor.enabledTargets.isEmpty)

            Button("설정…") {
                openSettingsWindow()
            }
            .keyboardShortcut(",")

            Button("ec2bar 정보…") {
                openAboutWindow()
            }

            Toggle("로그인 시 실행", isOn: $launchAtLogin)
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

            Button("종료") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            monitor.reloadSettingsIfChanged()
            monitor.refreshCLIResolution()
        }
    }

    @ViewBuilder
    private func singleTargetSection(_ target: EC2Target) -> some View {
        let rt = monitor.runtime(for: target)
        let host = monitor.resolvedSSHHost(for: target)

        Text("\(rt.symbol(checkReachability: target.checkSSHReachability)) \(target.displayName) — \(rt.summary(checkReachability: target.checkSSHReachability))")

        if let checked = rt.lastChecked {
            Text("마지막 확인 \(checked.formatted(date: .omitted, time: .standard))")
        }
        if let est = rt.costEstimate {
            Text(estimateLine(est))
        }
        if let ip = rt.publicIP {
            Text("Public IP: \(ip)")
        }
        if let err = rt.lastError {
            Text("⚠️ \(String(err.prefix(80)))")
        }

        Divider()

        targetActionButtons(target: target, runtime: rt, resolvedHost: host)
    }

    @ViewBuilder
    private func multiTargetSubmenu(_ target: EC2Target) -> some View {
        let rt = monitor.runtime(for: target)
        let host = monitor.resolvedSSHHost(for: target)
        let sym = rt.symbol(checkReachability: target.checkSSHReachability)
        let sum = rt.summary(checkReachability: target.checkSSHReachability)

        Menu("\(sym) \(target.displayName) — \(sum)") {
            Text("\(target.instanceID)\(target.normalizedProfile.map { " · \($0)" } ?? "")")
            if let checked = rt.lastChecked {
                Text("마지막 확인 \(checked.formatted(date: .omitted, time: .standard))")
            }
            if let est = rt.costEstimate {
                Text(estimateLine(est))
            }
            if let ip = rt.publicIP {
                Button("Public IP 복사 (\(ip))") {
                    copyToPasteboard(ip)
                }
            }
            if let err = rt.lastError {
                Text("⚠️ \(String(err.prefix(80)))")
            }

            Divider()

            targetActionButtons(target: target, runtime: rt, resolvedHost: host)
        }
    }

    @ViewBuilder
    private func targetActionButtons(
        target: EC2Target,
        runtime rt: TargetRuntimeState,
        resolvedHost: String?
    ) -> some View {
        Button("켜기") {
            Task { await monitor.start(targetID: target.id) }
        }
        .disabled(rt.busy || rt.state != .stopped)

        Button("끄기…") {
            confirmStop(target: target)
        }
        .disabled(rt.busy || rt.state != .running)

        let sshTitle: String = {
            if let resolvedHost {
                return "터미널에서 \(target.sshCommand(resolvedHost: resolvedHost))"
            }
            return "터미널에서 SSH 접속"
        }()

        Button(sshTitle) {
            guard let resolvedHost else { return }
            TerminalLauncher.openSSH(command: target.sshCommand(resolvedHost: resolvedHost))
        }
        .disabled(!monitor.canOpenSSH(for: target))
    }

    @ViewBuilder
    private var costExplorerMenuSection: some View {
        let profiles = monitor.configuredProfiles
        if profiles.count == 1, let profile = profiles.first {
            let report = monitor.costReportByProfile[profile]
            Menu(costMenuTitle(profile: profile, report: report)) {
                costReportSubmenuContent(profile: profile, report: report)
            }
        } else {
            Menu("💰 AWS 실제 청구액 (Cost Explorer)") {
                ForEach(profiles, id: \.self) { profile in
                    let report = monitor.costReportByProfile[profile]
                    Menu(costMenuTitle(profile: profile, report: report)) {
                        costReportSubmenuContent(profile: profile, report: report)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func costReportSubmenuContent(profile: String, report: CostReport?) -> some View {
        if let report {
            Text("\(report.startDate) ~ \(report.endDate) (\(report.cached ? "캐시" : "최신"))")
            Text("총 청구액: \(String(format: "$%.2f", report.totalUSD)) \(report.currency)")
            if !report.breakdown.isEmpty {
                Divider()
                ForEach(report.breakdown.prefix(5), id: \.key) { item in
                    Text("\(item.key): \(String(format: "$%.2f", item.amountUSD))")
                }
            }
            Divider()
        }

        if let err = monitor.lastCostError {
            Text("⚠️ \(String(err.prefix(80)))")
            Divider()
        }

        Button(monitor.isLoadingCost ? "조회 중…" : "이번 달 청구액 조회 (6h 캐시)") {
            Task { await monitor.fetchActualCost(profile: profile, period: .mtd, forceRefresh: false) }
        }
        .disabled(monitor.isLoadingCost || monitor.resolvedAWSCLI == nil)

        if report != nil {
            Button("캐시 무시하고 새로 조회 ($0.01)") {
                Task { await monitor.fetchActualCost(profile: profile, period: .mtd, forceRefresh: true) }
            }
            .disabled(monitor.isLoadingCost || monitor.resolvedAWSCLI == nil)
        }
    }

    private func costMenuTitle(profile: String, report: CostReport?) -> String {
        if let report {
            return String(format: "💰 %@ MTD: $%.2f", profile, report.totalUSD)
        }
        return "💰 실제 청구액 조회 (\(profile))"
    }

    private func estimateLine(_ est: CostEstimate) -> String {
        if let uptime = est.formattedUptime, let session = est.formattedSessionCost {
            return "가동 \(uptime) · \(session) (\(est.instanceType) · \(est.formattedHourlyRate))"
        }
        return "\(est.instanceType) · \(est.formattedHourlyRate) (24/7 ~$\(String(format: "%.1f", est.monthly24x7USD))/월)"
    }

    private func openSettingsWindow() {
        openWindow(id: "settings")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openAboutWindow() {
        openWindow(id: "about")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func confirmStop(target: EC2Target) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(target.displayName) 인스턴스를 끌까요?"
        alert.informativeText = "\(target.instanceID)의 실행 중인 작업과 열린 SSH 세션이 끊깁니다. EBS 디스크는 유지됩니다."
        alert.addButton(withTitle: "끄기")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn {
            let latest = monitor.runtime(for: target)
            guard !latest.busy, latest.state == .running else { return }
            Task { await monitor.stop(targetID: target.id) }
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
