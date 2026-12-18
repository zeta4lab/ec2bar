import AppKit
import Foundation

@MainActor
enum TerminalLauncher {
    static func openSSH(command: String) {
        let escaped = escapeForAppleScript(command)
        let source = """
        tell application "Terminal"
            do script "\(escaped)"
            activate
        end tell
        """

        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            showErrorAlert(message: "AppleScript를 초기화할 수 없습니다.")
            return
        }
        _ = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let reason = (errorDict[NSAppleScript.errorMessage] as? String)
                ?? (errorDict[NSAppleScript.errorBriefMessage] as? String)
                ?? "알 수 없는 오류"
            showErrorAlert(
                message: "Terminal.app을 열지 못했습니다.",
                detail: "\(reason)\n\n시스템 설정 > 개인정보 보호 및 보안 > 자동화에서 ec2bar의 Terminal 제어를 허용해 주세요."
            )
        }
    }

    private static func escapeForAppleScript(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func showErrorAlert(message: String, detail: String? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let detail {
            alert.informativeText = detail
        }
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }
}
