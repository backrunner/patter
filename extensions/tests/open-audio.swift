// Start a separate copy of the packaged desktop app through its normal
// document-open handler, with an isolated home and process-local preferences.
import AppKit

let app = URL(fileURLWithPath: CommandLine.arguments[1])
let audio = URL(fileURLWithPath: CommandLine.arguments[2])
let home = CommandLine.arguments[3]
let configuration = NSWorkspace.OpenConfiguration()
configuration.createsNewApplicationInstance = true
configuration.activates = false
configuration.environment = ["HOME": home, "CFFIXED_USER_HOME": home]
configuration.arguments = ["-openedBefore", "YES", "-saveTranscripts", "YES", "-target", "Chinese",
                           "-inferenceEndpoints.v1", "<7b2264657669636573223a5b5d2c22737461676573223a7b7d2c226f7665727269646573223a7b7d7d>",
                           "-excludedSources", "()", "-understoodLanguages", "()"]
var completed = false
NSWorkspace.shared.open([audio], withApplicationAt: app, configuration: configuration) { instance, error in
    guard let instance, instance.bundleURL?.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path else {
        FileHandle.standardError.write(Data((error?.localizedDescription ?? "Unexpected application").utf8))
        exit(1)
    }
    print(instance.processIdentifier)
    completed = true
}
while !completed { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
