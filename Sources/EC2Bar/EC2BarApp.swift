import AppKit
import EC2BarCore
import SwiftUI

@main
struct EC2BarApp: App {
    @State private var monitor = InstanceMonitor()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(monitor: monitor)
        } label: {
            Text(monitor.menuBarTitle)
        }

        Window("ec2bar 설정", id: "settings") {
            SettingsView(monitor: monitor)
        }
        .defaultSize(width: 680, height: 480)
        .windowResizability(.contentMinSize)

        Window("ec2bar 정보", id: "about") {
            AboutView(monitor: monitor)
        }
        .windowResizability(.contentSize)
    }
}
