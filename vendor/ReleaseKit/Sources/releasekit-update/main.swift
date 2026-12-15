import Foundation
import ReleaseUpdate

let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
exit(await UpdateHelper.run(executable: executable, arguments: Array(CommandLine.arguments.dropFirst())))
