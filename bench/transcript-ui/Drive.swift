import AppKit
import ApplicationServices

struct Problem: Error, CustomStringConvertible { let description: String; init(_ text: String) { description = text } }
setbuf(stdout,nil)
let pid = pid_t(CommandLine.arguments[1])!
let launchDeadline = Date().addingTimeInterval(8)
while NSRunningApplication(processIdentifier:pid)?.bundleIdentifier != "app.patter.qa.archive", Date() < launchDeadline { usleep(100_000) }
guard AXIsProcessTrusted(), NSRunningApplication(processIdentifier:pid)?.bundleIdentifier == "app.patter.qa.archive" else {
    throw Problem("The isolated archive QA app and existing Accessibility permission are required.")
}
let app = AXUIElementCreateApplication(pid)
func attribute(_ item: AXUIElement, _ key: String) -> AnyObject? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
    return result
}
struct Node {
    let element: AXUIElement
    let role: String
    let labels: [String]
    init(_ e: AXUIElement) {
        element = e
        role = attribute(e,"AXRole") as? String ?? ""
        labels = ["AXTitle","AXDescription","AXValue","AXHelp","AXPlaceholderValue"].compactMap { attribute(e,$0) as? String }
    }
    func has(_ text:String) -> Bool { labels.contains(text) }
    var enabled: Bool { attribute(element,"AXEnabled") as? Bool ?? true }
}
func nodes(_ e: AXUIElement, _ depth:Int = 0) -> [Node] {
    let n = Node(e)
    guard depth < 18, !["AXMenuBar","AXBrowser"].contains(n.role) else {return [n]}
    let children = attribute(e,"AXChildren") as? [AXUIElement] ?? []
    let limit = n.role == "AXOutline" && !n.has("Sidebar") ? 8 : 40
    return [n] + children.prefix(limit).flatMap {nodes($0,depth+1)}
}
func wait(_ label:String, _ predicate: ([Node])->Bool) throws {
    let end = Date().addingTimeInterval(8)
    while Date() < end { if predicate(nodes(app)) { return }; usleep(80_000) }
    throw Problem("Timed out: " + label)
}
func find(_ role:String, _ text:String) throws -> Node {
    let all = nodes(app)
    guard let n = all.first(where: { $0.role == role && $0.has(text) }) else {
        let controls = all.filter { ["AXWindow","AXPopUpButton","AXMenuButton"].contains($0.role) }.map { $0.role + " " + $0.labels.joined(separator:"/") }
        throw Problem("Missing " + role + " " + text + " among " + controls.joined(separator:", "))
    }
    return n
}
func press(_ n: Node) throws {
    guard n.enabled, AXUIElementPerformAction(n.element,"AXPress" as CFString) == .success else {throw Problem("Cannot press " + n.labels.joined(separator:" "))}
}
func key(_ code: CGKeyCode, flags:CGEventFlags = [], text:String? = nil) {
    for down in [true,false] {
        let event = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down)!
        event.flags = flags
        if let text {
            let chars = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength:chars.count,unicodeString:chars)
        }
        event.postToPid(pid)
        usleep(15_000)
    }
}
func search(_ query:String) throws {
    let editor = try find("AXTextField","Search transcript")
    guard AXUIElementSetAttributeValue(editor.element,"AXFocused" as CFString,kCFBooleanTrue) == .success else { throw Problem("Cannot focus search") }
    usleep(100_000); key(0,flags:.maskCommand); key(51)
    for ch in query { key(0,text:String(ch)) }
}
func page(_ button:String,_ expected:String) throws {
    try press(find("AXButton",button))
    try wait(expected) { $0.contains { $0.has(expected) } }
}
func source(_ choice:String) throws {
    try press(find("AXPopUpButton","Show one source"))
    try wait(choice) { $0.contains { $0.role == "AXMenuItem" && $0.has(choice) } }
    try press(find("AXMenuItem",choice))
}
func openSaved() throws {
    try press(find("AXButton","Saved sessions"))
    var session: Node?
    try wait("first-open saved session sheet") { all in
        session = all.first { $0.role == "AXButton" && $0.labels.contains { $0.contains(" · 1372") && $0.contains("QA Lecture") && $0.contains("QA Travel") } }
        return session != nil
    }
    try press(session!)
    try wait("first archive page") { $0.contains { $0.has("Archive QA row 0001") } }
}
try wait("controlled sidebar") { $0.contains { $0.role == "AXStaticText" && $0.has("Transcript") } }
var row = try find("AXStaticText","Transcript").element
while Node(row).role != "AXRow" {
    guard let parent = attribute(row,"AXParent") else {throw Problem("Missing transcript sidebar row")}
    row = parent as! AXUIElement
}
guard AXUIElementSetAttributeValue(row,"AXSelected" as CFString,kCFBooleanTrue) == .success else {throw Problem("Cannot select transcript")}
try wait("transcript toolbar") { $0.contains { $0.has("Saved sessions") } }
try openSaved()
print("PASS: first opening of Saved sessions lists the 1,372-row fixture. Page 1 starts with row 0001.")
for i in 1...6 {
    let suffix = i == 6 ? " · acrosspage" : ""
    try page("Next page", String(format:"Archive QA row %04d",i*200+1) + suffix)
}
guard try !find("AXButton","Next page").enabled else {throw Problem("Final archive page still has a next page")}
try page("Previous page","Archive QA row 1001")
print("PASS: pages 2–7 start with rows 0201/0401/0601/0801/1001/1201; last page disables Next, and Previous returns to row 1001.")
try search("acrosspage")
let lecture = "Archive QA row 1201 · acrosspage", travel = "Archive QA row 1202 · acrosspage"
try wait("cross-page search") { all in all.contains { $0.has(lecture) } && all.contains { $0.has(travel) } }
try source("QA Travel")
try wait("source + search") { all in all.contains { $0.has(travel) } && !all.contains { $0.has(lecture) } }
try source("QA Lecture")
try wait("alternate source + search") { all in all.contains { $0.has(lecture) } && !all.contains { $0.has(travel) } }
print("PASS: searching from page 6 finds both page-7 rows, then each source selection shows only its corresponding match.")
try press(find("AXButton","Return to Current Session"))
try wait("return from filtered history") { !$0.contains { $0.has("Return to Current Session") } }
try openSaved()
try page("Next page","Archive QA row 0201")
try press(find("AXMenuButton","Export transcript"))
try wait("export menu") { $0.contains { $0.role == "AXMenuItem" && $0.has("Text (.txt)") } }
try press(find("AXMenuItem","Text (.txt)"))
try wait("save panel") { $0.contains { $0.role == "AXWindow" && $0.has("Save") } }
let target = URL(fileURLWithPath: CommandLine.arguments[2])
let folder = target.deletingLastPathComponent()
func saveWindowFocused() -> Bool {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let current = attribute(app,"AXFocusedWindow") else {return false}
    var top = current as! AXUIElement
    for _ in 0..<5 {
        let n = Node(top)
        if n.role == "AXWindow" && (n.has("Save") || n.has("Go to Folder") || n.has("Go to the folder:")) { return true }
        if n.role == "AXSheet", nodes(top).contains(where: { $0.role == "AXComboBox" || $0.has("Go to the folder:") }) { return true }
        guard let parent = attribute(top,"AXParent") else { break }
        top = parent as! AXUIElement
    }
    return false
}
func sendModalKey(_ code:CGKeyCode, flags:CGEventFlags = [], text:String? = nil) throws {
    guard saveWindowFocused() else { let win = attribute(app,"AXFocusedWindow").map { Node($0 as! AXUIElement) }
        throw Problem("The isolated Save window lost focus at key \(code), QA focused window: \(win?.role ?? "(none)") \(win?.labels ?? [])") }
    for down in [true,false] {
        let e = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down)!
        e.flags = flags
        if let text {
            let chars = Array(text.utf16)
            e.keyboardSetUnicodeString(stringLength:chars.count,unicodeString:chars)
        }
        e.post(tap:.cghidEventTap)
        usleep(25_000)
    }
}
// Native save panels may restore the account's usual Documents folder. Select only our unique test destination.
if !(try find("AXPopUpButton","Where:")).labels.contains(folder.lastPathComponent) {
    _ = NSRunningApplication(processIdentifier:pid)?.activate(options:[.activateAllWindows])
    try wait("verified foreground QA save window") { _ in saveWindowFocused() }
    try sendModalKey(5,flags:[.maskCommand,.maskShift])
    try wait("Go to Folder in controlled Save panel") { $0.contains { $0.role == "AXSheet" || $0.role == "AXComboBox" } }
    try sendModalKey(0,flags:.maskCommand)
    try sendModalKey(0,text:folder.path)
    usleep(500_000)
    try sendModalKey(36)
    try wait("save destination resolved to unique temporary directory") { $0.contains { $0.role == "AXPopUpButton" && $0.has(folder.lastPathComponent) } }
}
try press(find("AXButton","Save"))
try wait("written QA export") { _ in FileManager.default.fileExists(atPath:target.path) }
try press(find("AXButton","Return to Current Session"))
try wait("return to live session") { all in all.contains { $0.has("No captions") } && !all.contains { $0.has("Return to Current Session") } }
try openSaved()
print("PASS: exported from page 2 via the native Save dialog; Return to current session shows the empty live session and reopening history starts at page 1.")
