/// What draws the screens, put into the copy of the project's app in place of its own start.
/// For each one it writes a picture and where its controls are, and then leaves.
enum ScreenHarness {
    /// `log.txt` says how far it is: the screen that stops everything is the last one that started.
    private static let shared = #"""

        enum ArchLensOut {
            static let place = ProcessInfo.processInfo.environment["ARCHLENS_OUT"] ?? "", first = Int(ProcessInfo.processInfo.environment["ARCHLENS_FROM"] ?? "") ?? 0
            static func log(_ text: String) {
                let path = place + "/log.txt"
                if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
                guard let file = FileHandle(forWritingAtPath: path) else { return }
                file.seekToEndOfFile(); file.write(Data((text + "\n").utf8)); file.closeFile()
            }
            static func save(_ index: Int, _ picture: Data?, _ size: CGSize, _ controls: [[String: Any]]) {
                guard let picture, let about = try? JSONSerialization.data(withJSONObject: ["width": Double(size.width), "height": Double(size.height), "controls": controls]) else { return log("empty \(index)") }
                FileManager.default.createFile(atPath: place + "/\(index).png", contents: picture)
                FileManager.default.createFile(atPath: place + "/\(index).json", contents: about)
                log("ok \(index)")
            }
            static func control(_ label: String, _ frame: CGRect, in area: CGRect) -> [String: Any]? {
                guard !label.isEmpty, frame.width > 1, frame.height > 1, area.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
                return ["label": label, "x": Double((frame.minX - area.minX) / area.width), "y": Double((frame.minY - area.minY) / area.height),
                        "width": Double(frame.width / area.width), "height": Double(frame.height / area.height)]
            }
            /// One flat color says nothing.
            static func isBlank(_ image: CGImage?) -> Bool {
                guard let image else { return true }
                var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
                guard let context = CGContext(data: &pixels, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
                return !stride(from: 4, to: pixels.count, by: 4).contains { at in (0..<3).contains { abs(Int(pixels[at + $0]) - Int(pixels[$0])) > 3 } }
            }
            /// A screen can fail without its sample’s data: leave without a crash report.
            static func quietly() {
                NSSetUncaughtExceptionHandler { FileHandle.standardError.write(Data("Fatal error: \($0.reason ?? $0.name.rawValue)\n".utf8)) }
                for each in [SIGILL, SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] {
                    signal(each) { _ in
                        var calls = [UnsafeMutableRawPointer?](repeating: nil, count: 24)
                        backtrace_symbols_fd(&calls, backtrace(&calls, 24), 2)
                        _exit(70)
                    }
                }
            }
        }

        """#

    static let phone = "\nimport SwiftUI\nimport UIKit\n" + shared + #"""
        @main enum ArchLensEntry {
            static func main() { ArchLensOut.quietly(); UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, "ArchLensAppDelegate") }
        }
        @objc(ArchLensAppDelegate) final class ArchLensAppDelegate: UIResponder, UIApplicationDelegate {
            func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
                let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
                configuration.delegateClass = ArchLensSceneDelegate.self
                return configuration
            }
        }
        @objc(ArchLensSceneDelegate) final class ArchLensSceneDelegate: UIResponder, UIWindowSceneDelegate {
            var window: UIWindow?
            func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
                guard let scene = scene as? UIWindowScene else { return }
                // SwiftUI says where its buttons are only to those who ask for it, such as VoiceOver and tests.
                if let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW), let turnOn = dlsym(library, "_AXSSetAutomationEnabled") {
                    unsafeBitCast(turnOn, to: (@convention(c) (Int32) -> Void).self)(1)
                }
                let window = UIWindow(windowScene: scene)
                self.window = window
                Task { @MainActor in
                    let shots = archLensShots()
                    for (index, make) in shots where index >= ArchLensOut.first {
                        ArchLensOut.log("start \(index)")
                        await Self.draw(index, make(), in: window)
                    }
                    ArchLensOut.log("done")
                    exit(0)
                }
            }
            static func draw(_ index: Int, _ made: Any, in window: UIWindow) async {
                let holder = UIViewController(), all = window.bounds
                holder.view.backgroundColor = .systemBackground
                var area = all
                let shown: UIViewController
                if let controller = made as? UIViewController { shown = controller } else if let view = made as? UIView { shown = UIViewController(); shown.view = view } else if let view = made as? any View {
                    let host = UIHostingController(rootView: archLensEnvironment(AnyView(view)))
                    shown = host
                    let size = host.sizeThatFits(in: all.size)
                    // A small piece of a screen, without the empty rest.
                    if size.height > 1, size.height < all.height * 0.75 { area = CGRect(x: 0, y: (all.height - size.height) / 2, width: all.width, height: size.height) }
                } else { return ArchLensOut.log("empty \(index)") }
                window.rootViewController = holder
                window.makeKeyAndVisible()
                holder.addChild(shown); holder.view.addSubview(shown.view); shown.view.frame = area; shown.didMove(toParent: holder)
                try? await Task.sleep(nanoseconds: 900_000_000)
                let crop = area == all ? all : area.insetBy(dx: 0, dy: -16).intersection(all)
                let format = UIGraphicsImageRendererFormat(); format.scale = 2
                let image = UIGraphicsImageRenderer(bounds: crop, format: format).image { _ in window.drawHierarchy(in: all, afterScreenUpdates: true) }
                var controls: [[String: Any]] = []
                func walk(_ object: NSObject, _ depth: Int) {
                    guard depth < 80, controls.count < 400 else { return }
                    if object.isAccessibilityElement {
                        let traits = object.accessibilityTraits
                        if traits.contains(.button) || traits.contains(.link) || object is UIControl, let control = ArchLensOut.control(object.accessibilityLabel ?? "", object.accessibilityFrame, in: crop) { controls.append(control) }
                        return
                    }
                    if let elements = object.accessibilityElements as? [NSObject], !elements.isEmpty { return elements.forEach { walk($0, depth + 1) } }
                    let count = object.accessibilityElementCount()
                    if count > 0, count < 2000 { return (0..<count).forEach { if let each = object.accessibilityElement(at: $0) as? NSObject { walk(each, depth + 1) } } }
                    if let view = object as? UIView { view.subviews.forEach { walk($0, depth + 1) } }
                }
                walk(holder.view, 0)
                ArchLensOut.save(index, ArchLensOut.isBlank(image.cgImage) ? nil : image.pngData(), crop.size, controls)
            }
        }

        """#

    static let mac = "\nimport SwiftUI\nimport AppKit\n" + shared + #"""
        @main @MainActor enum ArchLensEntry {
            static func main() {
                ArchLensOut.quietly()
                NSApplication.shared.setActivationPolicy(.prohibited)
                // SwiftUI says where its buttons are only to those who ask for it, such as VoiceOver.
                NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
                for (index, make) in archLensShots() where index >= ArchLensOut.first {
                    ArchLensOut.log("start \(index)")
                    draw(index, make())
                }
                ArchLensOut.log("done")
                exit(0)
            }
            static func draw(_ index: Int, _ made: Any) {
                let view: NSView
                var keep: NSViewController?
                if let controller = made as? NSViewController { view = controller.view; keep = controller } else if let made = made as? NSView { view = made } else if let made = made as? any View {
                    view = NSHostingView(rootView: archLensEnvironment(AnyView(made)).frame(minWidth: 200).padding(16).background(Color(nsColor: .windowBackgroundColor)))
                } else { return ArchLensOut.log("empty \(index)") }
                let fit = view.fittingSize, size = CGSize(width: min(max(fit.width, view.frame.width, 240), 1200), height: min(max(fit.height, view.frame.height, 44), 1000))
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = view
                if !(made is any View) {
                    view.wantsLayer = true
                    if view.layer?.backgroundColor == nil { view.effectiveAppearance.performAsCurrentDrawingAppearance { view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor } }
                }
                view.frame = CGRect(origin: .zero, size: size)
                RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                view.layoutSubtreeIfNeeded()
                guard let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return ArchLensOut.log("empty \(index)") }
                view.cacheDisplay(in: view.bounds, to: picture)
                var controls: [[String: Any]] = []
                let area = window.frame
                // By name: SwiftUI's own elements answer like NSAccessibility without saying so.
                func ask(_ object: NSObject, _ name: String) -> Any? { object.responds(to: Selector((name))) ? object.value(forKey: name) : nil }
                func walk(_ object: NSObject, _ depth: Int) {
                    guard depth < 80, controls.count < 400 else { return }
                    let frame = (ask(object, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
                    let top = CGRect(x: frame.minX - area.minX, y: area.maxY - frame.maxY, width: frame.width, height: frame.height)
                    let label = ["accessibilityLabel", "accessibilityTitle"].lazy.compactMap { ask(object, $0) as? String }.first { !$0.isEmpty } ?? ""
                    if let role = ask(object, "accessibilityRole") as? String, ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton"].contains(role),
                       let control = ArchLensOut.control(label, top, in: CGRect(origin: .zero, size: area.size)) { controls.append(control) }
                    (ask(object, "accessibilityChildren") as? [NSObject])?.forEach { walk($0, depth + 1) }
                }
                walk(view, 0)
                ArchLensOut.save(index, ArchLensOut.isBlank(picture.cgImage) ? nil : picture.representation(using: .png, properties: [:]), size, controls)
                _ = keep
            }
        }

        """#
}
