// hider, for hidden-window.test.js: a titled window ("Hider window") that's minimized 5 s after it shows, for 8 s,
// restored, then hidden 3 s later (ordered out, as Parallels hides its VM's window in Coherence mode) for good. Quits after 40 s. Shown without taking focus, all but 8 points of
// it off the right edge of the main screen. Prints each step as "<ms since 1970> <step>".
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screen = NSScreen.screens[0].frame
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
window.title = "Hider window"
window.orderFrontRegardless()
window.setFrameOrigin(NSPoint(x: screen.maxX - 8, y: screen.maxY - 60 - window.frame.height))
func step(_ name: String) {
    print("\(Int(Date().timeIntervalSince1970 * 1000)) \(name)")
    fflush(stdout)
}
step("start")
DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
    window.miniaturize(nil)
    step("minimized")
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
        window.deminiaturize(nil)
        step("restored")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            window.orderOut(nil)
            step("hidden")
        }
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 40) { exit(0) }
app.run()
