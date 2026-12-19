import EC2BarCLICore
import Foundation

@main
struct EC2BarCLIEntry {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let app = CLIApp()
        let code = await app.run(arguments: args)
        exit(code.rawValue)
    }
}
