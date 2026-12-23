import AppKit
import Combine
import Darwin
import Foundation
import SystemConfiguration

/// Runs the bundled `patter-host` so other Macs can pair and use this Mac's models.
@MainActor final class InferenceHostController: ObservableObject {
    struct Device: Decodable, Identifiable {
        var id: String
        var name: String
        var audio: Bool
        var text: Bool
        var audioRequests: Int?
        var textRequests: Int?
        var permissions: String {
            [audio ? l("Audio", "音频") : nil, text ? l("Text", "文本") : nil].compactMap { $0 }.joined(separator: " · ")
        }
    }
    @Published private(set) var running = false
    @Published private(set) var address = ""
    @Published private(set) var invitation: String?
    @Published private(set) var devices = [Device]()
    @Published private(set) var error: String?
    private var process: Process?
    private var input: FileHandle?
    private var advertiser: NetService?
    private var generation = UUID()
    private var pin = ""
    private var expiry: Task<Void,Never>?

    func start(asr:URL, mt:URL) {
        guard process == nil else { return }
        let helpers = Bundle.main.bundleURL.appending(path:"Contents/Helpers")
        let child = Process()
        child.executableURL = helpers.appending(path:"patter-host")
        child.arguments = ["0.0.0.0:49731",URL.applicationSupportDirectory.appending(path:"Patter/Host").path,
                           helpers.appending(path:"patter-mlx-worker").path, asr.path, mt.path]
        if let diarizer = ModelLibrary.selectedDiarizer() { child.arguments?.append(contentsOf: ["--diarization", diarizer.path]) }
        if let vad = ModelLibrary.selectedVAD() { child.arguments?.append(contentsOf: ["--vad", vad.path]) }
        if let draftMT = ModelLibrary.selectedDraftMT(primaryMT: mt) { child.arguments?.append(contentsOf: ["--draft-mt", draftMT.path]) }
        if let separator = ModelLibrary.selectedSeparator() { child.arguments?.append(contentsOf: ["--separator", separator.path]) }
        if let separator3 = ModelLibrary.selectedSeparator3() { child.arguments?.append(contentsOf: ["--separator-3spk", separator3.path]) }
        if let voiceprint = ModelLibrary.selectedVoiceprint() { child.arguments?.append(contentsOf: ["--voiceprint", voiceprint.path]) }
        let commands = Pipe(), events = Pipe()
        child.standardInput = commands
        child.standardOutput = events
        let token = UUID()
        generation = token
        child.terminationHandler = { [weak self] p in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.reset()
                if p.terminationStatus != 0 { self.error = l("Could not run the inference host. Check that port 49731 is available.", "推理主机未能运行，请检查端口 49731 是否可用。") }
            }
        }
        do { try child.run() } catch { self.error = error.localizedDescription; return }
        error = nil
        process = child
        running = true
        input = commands.fileHandleForWriting
        DispatchQueue.global(qos:.utility).async { [weak self] in
            var buffer = Data()
            let fd = events.fileHandleForReading.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                if buffer.count + count > 1 << 20 {
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                buffer.append(contentsOf: chunk.prefix(count))
                while let lf = buffer.firstIndex(of:10) {
                    let line = Data(buffer[..<lf]); buffer.removeSubrange(...lf)
                    DispatchQueue.main.async { [weak self] in self?.event(line, token:token) }
                }
            }
        }
    }
    private func event(_ data:Data, token:UUID) {
        guard token == generation, let body = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else { return }
        switch body["event"] as? String {
        case "ready":
            guard let port = body["port"] as? Int, let fingerprint = body["pin"] as? String else { return }
            pin = fingerprint
            let hostname = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } ?? ProcessInfo.processInfo.hostName
            address = "https://\(hostname):\(port)"
            let service = NetService(domain:"local.", type:"_patter._tcp.", name: Host.current().localizedName ?? "Patter", port:Int32(port))
            advertiser = service
            service.publish()
        case "invite":
            guard let code = body["code"] as? String, var link = URLComponents(string:address) else { return }
            link.scheme = "patter-pair"
            link.queryItems = [.init(name:"pin",value:pin),.init(name:"code",value:code)]
            invitation = link.string
            expiry?.cancel()
            expiry = Task { try? await Task.sleep(nanoseconds:300_000_000_000); if !Task.isCancelled { invitation = nil } }
        case "devices":
            if let rows = body["devices"], let bytes = try? JSONSerialization.data(withJSONObject:rows),
               let list = try? JSONDecoder().decode([Device].self,from:bytes) {
                if list.contains(where: { d in !devices.contains(where: { $0.id == d.id }) }) { invitation = nil }
                devices = list.sorted { $0.name < $1.name }
            }
        default: break
        }
    }
    private func command(_ object:[String:Any]) {
        guard let input else { return }
        do {
            var line = try JSONSerialization.data(withJSONObject:object); line.append(10)
            try input.write(contentsOf:line)
        } catch { self.error = error.localizedDescription }
    }
    func createInvitation(audio:Bool, text:Bool) { command(["action":"invite","audio":audio,"text":text]) }
    func revoke(_ id:String) { command(["action":"revoke","id":id]) }
    func stop() {
        let child = process
        command(["action":"stop"])
        try? input?.close()
        input = nil
        if let child, child.isRunning {
            let pid = child.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if child.isRunning {
                    child.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                        if child.isRunning { _ = Darwin.kill(pid, SIGKILL) }
                    }
                }
            }
        }
    }
    private func reset() {
        expiry?.cancel(); advertiser?.stop(); advertiser = nil
        input = nil; process = nil; running = false; invitation = nil; devices = []; address = ""
    }
}
