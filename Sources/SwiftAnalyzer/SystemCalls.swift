import ArchLensCore

/// Which calls into Apple's frameworks leave the app. Others are not effects.
/// shortcut: a list of the common ones, extend it when a project uses a framework it misses.
enum SystemCalls {
    private static let methods: [(types: Set<String>, names: Set<String>, kind: Effect.Kind)] = [
        (["URLSession"], ["data", "dataTask", "upload", "uploadTask", "download", "downloadTask", "bytes", "webSocketTask"], .network),
        (["URLSessionWebSocketTask"], ["send", "receive"], .network),
        (["NWConnection"], ["start", "send", "receive", "receiveMessage"], .network),
        (["NWListener", "NWBrowser"], ["start"], .network),
        (["FileManager"], ["createDirectory", "createFile", "copyItem", "moveItem", "removeItem", "replaceItem", "replaceItemAt",
                           "trashItem", "setAttributes", "createSymbolicLink", "linkItem"], .fileWrite),
        (["FileManager"], ["contents", "contentsOfDirectory", "enumerator", "attributesOfItem"], .fileRead),
        (["FileHandle"], ["write", "truncate", "synchronize"], .fileWrite),
        (["FileHandle"], ["read", "readToEnd", "readData", "readDataToEndOfFile"], .fileRead),
        (["Data", "String"], ["write"], .fileWrite),
        (["UserDefaults"], ["set", "setValue", "removeObject", "removePersistentDomain"], .settings),
        (["Process"], ["run", "launch"], .process),
        (["NSAppleScript"], ["executeAndReturnError", "executeAppleEvent"], .process),
        (["NSAppleEventDescriptor"], ["sendEvent"], .system),
        (["NSWorkspace"], ["open", "openApplication", "activateFileViewerSelecting", "selectFile"], .system),
        (["NSRunningApplication"], ["activate", "terminate", "forceTerminate", "hide"], .system),
        (["UIApplication"], ["open"], .system),
        (["NSApplication"], ["terminate"], .system),
        (["SMAppService"], ["register", "unregister"], .system),
        (["AVCaptureSession"], ["startRunning"], .system),
        (["AVCaptureDevice"], ["requestAccess"], .system),
        (["AVAudioEngine"], ["start"], .system),
        (["AVAudioRecorder"], ["record"], .system),
        (["AVAudioSession"], ["setActive", "requestRecordPermission"], .system),
        (["SCStream"], ["startCapture"], .system),
        (["CLLocationManager"], ["requestLocation", "startUpdatingLocation", "requestWhenInUseAuthorization", "requestAlwaysAuthorization"], .system),
        (["CBCentralManager", "CBPeripheralManager"], ["init", "scanForPeripherals", "startAdvertising"], .system),
        (["CGEvent"], ["post", "postToPid"], .system),
        (["NSPasteboard", "UIPasteboard"], ["setString", "setData", "writeObjects", "setPropertyList"], .system),
        (["UNUserNotificationCenter"], ["add"], .system),
        (["DistributedNotificationCenter"], ["post", "postNotificationName"], .system),
    ]
    private static let functions: [String: Effect.Kind] = [
        "SecItemAdd": .keychain, "SecItemUpdate": .keychain, "SecItemDelete": .keychain, "SecItemCopyMatching": .keychain,
        "connect": .network, "sendto": .network, "posix_spawn": .process, "popen": .process,
        "AXUIElementPerformAction": .system, "AXUIElementSetAttributeValue": .system, "AXUIElementPostKeyboardEvent": .system,
        "AudioObjectSetPropertyData": .system, "AudioHardwareCreateProcessTap": .system, "AudioHardwareCreateAggregateDevice": .system,
        "AudioHardwareDestroyProcessTap": .system, "AudioHardwareDestroyAggregateDevice": .system,
        "AudioDeviceStart": .system, "AudioDeviceStop": .system, "IOHIDDeviceSetReport": .system, "RegisterEventHotKey": .system,
        "MIDISend": .system, "MIDISendEventList": .system, "MIDIReceived": .system, "MIDIReceivedEventList": .system,
    ]
    private static let types = methods.reduce(into: Set<String>()) { $0.formUnion($1.types) }

    static func isSystemType(_ name: String) -> Bool { types.contains(name) }

    private static func base(_ name: String) -> String { String(name.prefix { $0 != "(" }) }

    static func effect(type: String?, name: String, line: Int, source: Edge.Source) -> Effect? {
        let base = base(name), kind: Effect.Kind?
        if let type {
            let reads = ["Data", "String"].contains(type) && (name.hasPrefix("init(contentsOf:") || name.hasPrefix("init(contentsOfFile:"))
            kind = reads ? .fileRead : methods.first { $0.types.contains(type) && $0.names.contains(base) }?.kind
        } else {
            kind = functions[base]
        }
        return kind.map { Effect(kind: $0, what: (type.map { $0 + "." } ?? "") + name, line: line, source: source) }
    }

    /// From the compiler's id of a symbol: `c:@F@SecItemAdd`, `c:objc(cs)NSFileManager(im)...`, `s:7Network12NWConnectionC4send...`.
    static func effect(usr: String, name: String, line: Int) -> Effect? {
        // `CGEvent.post(tap:)` is the C function CGEventPost.
        if usr.hasPrefix("c:@F@CGEventPost") { return Effect(kind: .system, what: "CGEvent.\(name)", line: line, source: .index) }
        if usr.hasPrefix("c:@F@") { return effect(type: nil, name: name, line: line, source: .index) }
        guard usr.hasPrefix("c:") || usr.hasPrefix("s:7Network") || usr.hasPrefix("s:10Foundation") || usr.hasPrefix("s:So") || usr.hasPrefix("s:SS10Foundation")
        else { return nil }
        if usr.hasPrefix("s:SS10Foundation") { return effect(type: "String", name: name, line: line, source: .index) }
        if usr.hasPrefix("s:10Foundation4DataV") { return effect(type: "Data", name: name, line: line, source: .index) }
        for type in types where type != "Data" && type != "String" {
            // Swift drops the NS of some Objective-C names; Process is NSTask.
            for spelled in [type, "NS" + type, type == "Process" ? "NSTask" : type]
            where usr.contains("(cs)\(spelled)(") || usr.contains("\(spelled.utf8.count)\(spelled)C") || usr.contains("\(spelled.utf8.count)\(spelled)a") {
                return effect(type: type, name: name, line: line, source: .index)
            }
        }
        return nil
    }
}
