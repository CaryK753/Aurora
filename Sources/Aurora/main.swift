import AppKit
import LogitechPlugin
import SwiftUI

// 这些参数会以 Aurora 的签名去点按界面、录屏录音、改登录项或写显示器。
// 正式包里直接退出：调用方就算能启动这个可执行文件，也借不到已经授给 Aurora 的隐私权限。
#if !AURORA_DEV_COMMANDS
do {
    let devOnly: Set<String> = [
        "--ax-dump", "--ax-click", "--ax-press", "--ax-select", "--ax-check",
        "--record-test", "--record-mic-test", "--record-pip-test", "--camera-test",
        "--login-on", "--login-off", "--display-ddc-write-test", "--action-demo",
        "--audio-tap-test", "--audio-mute-test", "--audio-service-test",
        "--audio-default-app-test", "--audio-default-listener-test",
        "--audio-default-chain-test", "--audio-default-test",
        "--logitech-verify"
    ]
    if CommandLine.arguments.contains(where: devOnly.contains) {
        fputs("这个诊断命令只在开发构建里可用。\n", stderr)
        exit(1)
    }
}
#endif

if CommandLine.arguments.contains("--logitech-diagnostics") || CommandLine.arguments.contains("--logitech-verify") {
    if CommandLine.arguments.contains("--logitech-verify"),
       NSRunningApplication.runningApplications(withBundleIdentifier: "com.cary.aurora").contains(where: { $0.processIdentifier != getpid() }) {
        print("请先退出正在运行的 Aurora，再执行硬件写入检查，避免两个进程争用鼠标。")
        exit(1)
    }
    let lines = LogitechDiagnostics.scan(verifyCurrentValues: CommandLine.arguments.contains("--logitech-verify"))
    print(lines.joined(separator: "\n"))
    exit(lines.contains(where: { $0.hasPrefix("error:") }) ? 1 : 0)
}

/// 临时诊断：把前台某个 App 的 AX 树打出来（用于核对系统设置里的开关真实状态）
if CommandLine.arguments.contains("--ax-dump") {
    var target = "com.apple.systempreferences"
    if let index = CommandLine.arguments.firstIndex(of: "--ax-dump"), index + 1 < CommandLine.arguments.count {
        let candidate = CommandLine.arguments[index + 1]
        if !candidate.hasPrefix("--") { target = candidate }
    }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: target)
    guard let app = apps.first else { print("未运行：\(target)"); exit(1) }
    var lines: [String] = []
    func walk(_ element: AXUIElement, depth: Int) {
        guard depth <= 16, lines.count < 900 else { return }
        var role = "", title = "", value = "", desc = "", ident = ""
        for (attr, out) in [("AXRole", 0), ("AXTitle", 1), ("AXValue", 2), ("AXDescription", 3), ("AXIdentifier", 4)] {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success, let v = raw {
                let text = String(describing: v)
                switch out {
                case 0: role = text
                case 1: title = text
                case 2: value = text
                case 3: desc = text
                default: ident = text
                }
            }
        }
        var extras: [String] = []
        for (name, label) in [("AXEnabled", "enabled"), ("AXSelected", "selected")] {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success, let v = raw {
                extras.append("\(label)=\(v)")
            }
        }
        lines.append(String(repeating: "  ", count: depth) + role + " | " + (title.isEmpty ? value : title) + (desc.isEmpty ? "" : " | d=" + desc) + (ident.isEmpty || ident == "nil" ? "" : " | id=" + ident) + (extras.isEmpty ? "" : " | " + extras.joined(separator: " ")))
        var children: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
           let list = children as? [AXUIElement] {
            for child in list { walk(child, depth: depth + 1) }
        }
    }
    func find(_ element: AXUIElement, matching needle: String, depth: Int) -> AXUIElement? {
        guard depth <= 16 else { return nil }
        for attr in ["AXDescription", "AXTitle", "AXValue"] {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success, let v = raw,
               String(describing: v).contains(needle) {
                return element
            }
        }
        var children: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
           let list = children as? [AXUIElement] {
            for child in list { if let hit = find(child, matching: needle, depth: depth + 1) { return hit } }
        }
        return nil
    }

    // --ax-click x,y：在屏幕坐标（点）点一下，用于操作侧栏这类 AXPress 无效的控件
    if let index = CommandLine.arguments.firstIndex(of: "--ax-click"), index + 1 < CommandLine.arguments.count {
        let parts = CommandLine.arguments[index + 1].split(separator: ",").compactMap { Double($0) }
        if parts.count == 2 {
            let point = CGPoint(x: parts[0], y: parts[1])
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                    .post(tap: .cghidEventTap)
                usleep(30_000)
            }
            print("// clicked \(point.x),\(point.y)")
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        }
    }

    let root = AXUIElementCreateApplication(app.processIdentifier)
    // --ax-press 标签：先点一下这个按钮，等待界面切换后再 dump
    // --ax-select 标签：选中侧栏行（AXPress 对 AXRow 无效）
    if let index = CommandLine.arguments.firstIndex(of: "--ax-select"), index + 1 < CommandLine.arguments.count {
        let needle = CommandLine.arguments[index + 1]
        func rowContaining(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            guard depth <= 16 else { return nil }
            var role = ""
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXRole" as CFString, &raw) == .success, let v = raw {
                role = String(describing: v)
            }
            if role == "AXRow", find(element, matching: needle, depth: 0) != nil { return element }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                for child in list { if let hit = rowContaining(child, depth: depth + 1) { return hit } }
            }
            return nil
        }
        if let row = rowContaining(AXUIElementCreateApplication(app.processIdentifier), depth: 0) {
            let result = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            print("// selected \(needle) -> \(result.rawValue)")
        } else {
            print("// row not found: \(needle)")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
    }

    // --ax-check 标签：勾选与这段文字同组的复选框（系统设置里的开关都长这样）
    if let index = CommandLine.arguments.firstIndex(of: "--ax-check"), index + 1 < CommandLine.arguments.count {
        let needle = CommandLine.arguments[index + 1]
        let app0 = AXUIElementCreateApplication(app.processIdentifier)
        if let label = find(app0, matching: needle, depth: 0) {
            var parent: CFTypeRef?
            if AXUIElementCopyAttributeValue(label, kAXParentAttribute as CFString, &parent) == .success,
               let group = parent {
                let groupElement = unsafeBitCast(group, to: AXUIElement.self)
                var children: CFTypeRef?
                if AXUIElementCopyAttributeValue(groupElement, kAXChildrenAttribute as CFString, &children) == .success,
                   let list = children as? [AXUIElement] {
                    for child in list {
                        var role: CFTypeRef?
                        AXUIElementCopyAttributeValue(child, "AXRole" as CFString, &role)
                        if let r = role, String(describing: r) == "AXCheckBox" {
                            print("// toggling checkbox near \(needle) -> \(AXUIElementPerformAction(child, kAXPressAction as CFString).rawValue)")
                            break
                        }
                    }
                }
            }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
    }

    var needles: [String] = []
    for (i, arg) in CommandLine.arguments.enumerated() where arg == "--ax-press" {
        if i + 1 < CommandLine.arguments.count { needles.append(CommandLine.arguments[i + 1]) }
    }
    for needle in needles {
        if let hit = find(root, matching: needle, depth: 0) {
            let result = AXUIElementPerformAction(hit, kAXPressAction as CFString)
            print("// pressed \(needle) -> \(result.rawValue)")
        } else {
            print("// not found: \(needle)")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
    }

    walk(root, depth: 0)
    print(lines.joined(separator: "\n"))
    exit(0)
}

if CommandLine.arguments.contains("--permission-probe") {
    let data = try JSONEncoder().encode(PermissionSnapshot.capture())
    FileHandle.standardOutput.write(data)
    exit(0)
}

// Swift 包的 main 入口：以 accessory 模式常驻菜单栏
var auroraDelegate: AppDelegate?

if CommandLine.arguments.contains("--file-lock-test") {
    if let error = FileLockService.selfTest() {
        fputs(error + "\n", stderr)
        exit(1)
    }
    print("file lock ok")
    exit(0)
}

if CommandLine.arguments.contains("--update-script") {
    // 开发用：打印替换脚本。路径和团队标识由调用方作为参数传入，不写进脚本正文。
    print(UpdateService.installScript())
    exit(0)
}

if CommandLine.arguments.contains("--update-test") {
    final class Box: @unchecked Sendable {
        var done = false
        var text = ""
    }
    let box = Box()
    MainActor.assumeIsolated {
        let service = UpdateService()
        let deep = CommandLine.arguments.contains("--download")
        Task { @MainActor in
            box.text = deep ? await service.diagnoseWithDownload() : await service.diagnose()
            box.done = true
        }
    }
    while !box.done {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    print(box.text)
    exit(box.text.hasPrefix("失败") ? 1 : 0)
}

if CommandLine.arguments.contains("--toggle-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated {
        code = SelfTest.toggleRoundTrip()
    }
    exit(code)
}

if CommandLine.arguments.contains("--action-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.customActionRoundTrip() }
    exit(code)
}

if CommandLine.arguments.contains("--action-demo") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.createDemoAction() }
    exit(code)
}

if CommandLine.arguments.contains("--login-off") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.setLoginItem(false) }
    exit(code)
}

if CommandLine.arguments.contains("--login-on") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.setLoginItem(true) }
    exit(code)
}

if CommandLine.arguments.contains("--energy-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.energyRoundTrip() }
    exit(code)
}

if CommandLine.arguments.contains("--scroll-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.scrollTransform() }
    exit(code)
}

if let index = CommandLine.arguments.firstIndex(of: "--screen-render") {
    let args = CommandLine.arguments
    let pattern = index + 1 < args.count ? args[index + 1] : "white"
    let path = index + 2 < args.count ? args[index + 2] : "/tmp/aurora-pattern.png"
    var code: Int32 = 0
    MainActor.assumeIsolated {
        code = DevPreview.renderScreenPattern(pattern, to: path)
    }
    exit(code)
}

if let index = CommandLine.arguments.firstIndex(of: "--keytest-render") {
    let path = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : "/tmp/aurora-keytest.png"
    var code: Int32 = 0
    MainActor.assumeIsolated { code = DevPreview.renderKeyTest(to: path) }
    exit(code)
}

if let index = CommandLine.arguments.firstIndex(of: "--render") {
    let args = CommandLine.arguments
    let module = index + 1 < args.count ? args[index + 1] : "overview"
    let path = index + 2 < args.count ? args[index + 2] : "/tmp/aurora-render.png"
    let appearance = index + 3 < args.count ? args[index + 3] : "dark"
    let height = index + 4 < args.count ? (Double(args[index + 4]) ?? 0) : 0
    let width = index + 5 < args.count ? (Double(args[index + 5]) ?? 0) : 0
    var code: Int32 = 0
    MainActor.assumeIsolated {
        code = DevPreview.render(module: module, to: path, appearance: appearance, height: height, width: width)
    }
    exit(code)
}

if CommandLine.arguments.contains("--editor-snapshot") {
    let args = CommandLine.arguments
    let index = args.firstIndex(of: "--editor-snapshot")!
    let path = index + 1 < args.count ? args[index + 1] : "/tmp/aurora-editor.png"
    let appearance = index + 2 < args.count ? args[index + 2] : "dark"
    var code: Int32 = 0
    MainActor.assumeIsolated { code = WindowSnapshot.captureEditor(to: path, appearance: appearance) }
    exit(code)
}

if let index = CommandLine.arguments.firstIndex(of: "--snapshot") {
    let args = CommandLine.arguments
    let module = index + 1 < args.count ? args[index + 1] : "overview"
    let path = index + 2 < args.count ? args[index + 2] : "/tmp/aurora-snapshot.png"
    let appearance = index + 3 < args.count ? args[index + 3] : "dark"
    var code: Int32 = 0
    // --snapshot logitech-setup2：罗技向导第 3 步的真窗口快照
    if module.hasPrefix("logitech-setup") {
        let step = Int(module.dropFirst("logitech-setup".count)) ?? 0
        MainActor.assumeIsolated { code = WindowSnapshot.captureSetup(step: step, to: path, appearance: appearance) }
        exit(code)
    }
    // --snapshot whatsnew：「新功能」窗口的真窗口快照
    if module == "whatsnew" {
        MainActor.assumeIsolated { code = WindowSnapshot.captureWhatsNew(to: path, appearance: appearance) }
        exit(code)
    }
    MainActor.assumeIsolated {
        code = WindowSnapshot.capture(module: module, to: path, appearance: appearance)
    }
    exit(code)
}

if CommandLine.arguments.contains("--audio-mute-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioMuteLeak() }
    exit(code)
}

if CommandLine.arguments.contains("--record-mic-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.recorderRoundTrip(seconds: 3, microphone: true) }
    exit(code)
}

if CommandLine.arguments.contains("--record-test") {
    let args = CommandLine.arguments
    let index = args.firstIndex(of: "--record-test")!
    let seconds = index + 1 < args.count ? (Double(args[index + 1]) ?? 6) : 6
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.recorderRoundTrip(seconds: seconds) }
    exit(code)
}

/// 画中画录制自测：开启摄像头气泡录一段，用来核对气泡是否真的被录进画面
if CommandLine.arguments.contains("--record-pip-test") {
    let args = CommandLine.arguments
    let index = args.firstIndex(of: "--record-pip-test")!
    let seconds = index + 1 < args.count ? (Double(args[index + 1]) ?? 4) : 4
    var code: Int32 = 0
    MainActor.assumeIsolated {
        // 覆盖层是 AppKit 窗口，没有启动好的 NSApplication 就不会真正上屏，
        // 那样录到的画面里自然也没有气泡
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        code = SelfTest.recorderRoundTrip(seconds: seconds, pip: true)
    }
    exit(code)
}

if CommandLine.arguments.contains("--canvas-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.canvasInteraction() }
    exit(code)
}

if CommandLine.arguments.contains("--display-link-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.displayBrightnessLink() }
    exit(code)
}

if CommandLine.arguments.contains("--app-uninstall-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.appUninstall() }
    exit(code)
}

// 插入点定位（AX）必须在 App 启动完成后才可用，先 finishLaunching 再查
if CommandLine.arguments.contains("--caret-e2e-test") || CommandLine.arguments.contains("--caret-probe") {
    let wantsE2E = CommandLine.arguments.contains("--caret-e2e-test")
    var code: Int32 = 0
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        if wantsE2E {
            code = SelfTest.caretEndToEnd()
        } else {
            CaretLocator.diagnose().forEach { print($0) }
        }
    }
    exit(code)
}

if CommandLine.arguments.contains("--keystroke-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.keystrokeDisplay() }
    exit(code)
}

if CommandLine.arguments.contains("--mini-clipboard-position-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.miniClipboardPlacement() }
    exit(code)
}

if CommandLine.arguments.contains("--camera-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.cameraCheck() }
    exit(code)
}

if CommandLine.arguments.contains("--video-bezel-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.videoBezel() }
    exit(code)
}

if CommandLine.arguments.contains("--universal-thin-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.universalThin() }
    exit(code)
}

if CommandLine.arguments.contains("--storage-trash-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.storageTrash() }
    exit(code)
}

if CommandLine.arguments.contains("--storage-scan-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.storageScan() }
    exit(code)
}

if CommandLine.arguments.contains("--logitech-wizard-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.logitechWizard() }
    exit(code)
}

if CommandLine.arguments.contains("--import-scan") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.importScan() }
    exit(code)
}

if CommandLine.arguments.contains("--display-ddc-write-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.displayDDCWrite() }
    exit(code)
}

if CommandLine.arguments.contains("--display-ddc-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.displayDDCReport() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-service-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioServiceRoundTrip() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-default-app-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioDefaultInApp() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-default-listener-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioDefaultListener() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-default-chain-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioDefaultSwitchWithChain() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-default-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioDefaultSwitch() }
    exit(code)
}

if CommandLine.arguments.contains("--audio-tap-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.audioTapRoundTrip() }
    exit(code)
}

if CommandLine.arguments.contains("--brand-icons") {
    MainActor.assumeIsolated {
        let content = HStack(spacing: 12) {
            ForEach(["opencode", "antigravity"], id: \.self) { id in
                Group {
                    if let image = BrandMarks.image(for: id, size: 96) {
                        Image(nsImage: image).resizable().interpolation(.high)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 96, height: 96)
            }
        }
        .padding(16)
        .background(Color(white: 0.12))
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        if let image = renderer.nsImage,
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: "/tmp/aurora-brand.png"))
            print("saved")
        } else {
            print("render failed")
        }
    }
    exit(0)
}

if CommandLine.arguments.contains("--ai-scan") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.aiScan() }
    exit(code)
}

if CommandLine.arguments.contains("--net-check") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.networkEnvironmentCheck() }
    exit(code)
}

if CommandLine.arguments.contains("--ext-devices") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.externalDevices() }
    exit(code)
}

if CommandLine.arguments.contains("--clip-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.clipboardCompat() }
    exit(code)
}

if CommandLine.arguments.contains("--keyboard-clean-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.keyboardClean() }
    exit(code)
}

if CommandLine.arguments.contains("--welcome-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.welcomeFlow() }
    exit(code)
}

if CommandLine.arguments.contains("--clip-e2e") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.clipboardE2E() }
    exit(code)
}

if CommandLine.arguments.contains("--device-test") {
    var code: Int32 = 0
    MainActor.assumeIsolated { code = SelfTest.deviceScan() }
    exit(code)
}

/// 外壳资源自检：确认打包后的 app 能从 Contents/Resources/DeviceFrames 里读到 PNG 与清单
/// 键盘设置自检：直接读系统的功能键 / Fn 键真实键值，并做一次写入回读
if CommandLine.arguments.contains("--keyboard-report") {
    let global = UserDefaults.standard.object(forKey: "com.apple.keyboard.fnState") as? NSNumber
    let domain = CFPreferencesCopyAppValue(
        "com.apple.keyboard.fnState" as CFString, "com.apple.keyboard" as CFString
    ) as? NSNumber
    let fnUsage = (CFPreferencesCopyAppValue(
        "AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString
    ) as? NSNumber)?.intValue ?? 0
    print("F1–F12 标准功能键：NSGlobalDomain=\(global?.boolValue.description ?? "未设置") · com.apple.keyboard=\(domain?.boolValue.description ?? "未设置")")
    print("生效判定（任一为真即开启）：\(KeyboardService.readFunctionKeys())")
    print("Fn / 🌐 键功能：AppleFnUsageType=\(fnUsage)（\(FnKeyUsage(rawValue: fnUsage)?.title ?? "未知")）")
    exit(0)
}

if CommandLine.arguments.contains("--frames-report") {
    var code: Int32 = 0
    MainActor.assumeIsolated {
        let service = ScreenshotService.shared
        let frames = service.frames
        let directory = ScreenshotService.resourceURL("frames.json")?.deletingLastPathComponent().path ?? "未找到"
        let downloaded = frames.filter { $0.id.hasPrefix("imported-") == false && service.remoteIDs.contains($0.id) && service.isReady($0) }
        print("清单：\(directory)")
        print("设备外壳 \(frames.count) 款（导入 \(frames.filter { $0.id.hasPrefix("imported-") }.count) 款 · 远程 \(service.remoteIDs.count) 款，已下载 \(downloaded.count) 款）")
        for frame in frames {
            let state = service.remoteIDs.contains(frame.id)
                ? (service.isReady(frame) ? "已下载" : "需下载")
                : "内置"
            print("  · \(frame.id) — \(frame.device) · \(Int(frame.pixelWidth))×\(Int(frame.pixelHeight)) · 孔洞 \(Int(frame.screen.width))×\(Int(frame.screen.height)) · \(state)")
        }
        // 内置外壳的 PNG 必须在包里；远程的按需下载，缺了不算错
        let missing = checkMissingFrameFiles(in: directory)
        if !missing.isEmpty {
            print("✗ 有 \(missing.count) 张内置 PNG 没打进来：\(missing.joined(separator: "、"))")
        }
        print("默认外壳：\(service.defaultFrame.map { "\($0.device)（\(service.isDefaultAuto ? "自动识别" : "手动指定")）" } ?? "无")")
        print("同款配色：\(service.defaultFrameVariants.map(\.device).joined(separator: "、"))")
        print("缓存占用：\(ByteCountFormatter.string(fromByteCount: DeviceFrameDownload.cachedSize(), countStyle: .file))")
        if frames.isEmpty { print("✗ 没读到最后壳资源，检查 Contents/Resources/DeviceFrames") }
        code = frames.isEmpty || !missing.isEmpty ? 1 : 0
    }
    exit(code)
}

/// 按需下载自检：`--download-frame imac-24-blue`
if let index = CommandLine.arguments.firstIndex(of: "--download-frame") {
    let args = CommandLine.arguments
    guard index + 1 < args.count else {
        print("用法：--download-frame <外壳 id>")
        exit(2)
    }
    let wanted = args[index + 1]
    let box = ResultBox()
    Task { @MainActor in
        guard let frame = ScreenshotService.shared.frames.first(where: { $0.id == wanted }) else {
            print("✗ 没有这款外壳：\(wanted)")
            box.code = 1
            box.done = true
            return
        }
        let ok = await ScreenshotService.shared.ensureDownloaded(frame)
        print(ok ? "✓ 已就绪：\(frame.device)" : "✗ 下载失败：\(ScreenshotService.shared.downloadFailure ?? "未知原因")")
        print("缓存：\(DeviceFrameDownload.cacheDirectory.path)")
        box.code = ok ? 0 : 1
        box.done = true
    }
    // 等下载落地（自检用，超时 60 秒就放弃）
    let deadline = Date().addingTimeInterval(60)
    while !box.done && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    if !box.done { print("✗ 下载超时") }
    exit(box.done ? box.code : 1)
}

/// 命令行自检里异步任务回传结果用
final class ResultBox {
    var code: Int32 = 0
    var done = false
}

/// frames.json 里标了内置、但包内找不到的 PNG
func checkMissingFrameFiles(in directory: String) -> [String] {
    let manifest = URL(fileURLWithPath: directory).appendingPathComponent("frames.json")
    guard let data = try? Data(contentsOf: manifest),
          let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    return list.filter { ($0["remote"] as? Bool) != true }
        .compactMap { $0["file"] as? String }
        .filter { ScreenshotService.resourceURL($0) == nil }
}

/// 更新说明解析自检：打印当前版本的结构化说明，顺带跑一段截图里那种 HTML 的回归用例
if CommandLine.arguments.contains("--notes-report") {
    var dirty = false
    MainActor.assumeIsolated {
        let preview = ReleaseNotesStore.previewContent()
        print("CHANGELOG：\(ReleaseNotesStore.changelogURL()?.path ?? "未找到")")
        print("版本 \(preview.version) · 主题「\(preview.notes?.headline ?? "-")」· \(preview.notes?.sections.count ?? 0) 组 · \(preview.notes?.itemCount ?? 0) 条")
        for section in preview.notes?.sections ?? [] {
            print("\n[\(section.title.isEmpty ? "（无小标题）" : section.title)]")
            for item in section.items {
                print("  · \(item.title.isEmpty ? "（无小标题）" : item.title)")
                if !item.detail.isEmpty {
                    let detail = item.detail.replacingOccurrences(of: "\n", with: " ")
                    print("    \(detail.prefix(56))…")
                }
            }
        }

        let html = """
        <h2>Aurora v1.4.0</h2>
        <p><strong>存储、显示器与鼠标。</strong></p>
        <h3>新增</h3>
        <ul>
        <li><strong>罗技鼠标设置向导</strong>：检测到（疑似）罗技鼠标后发一条系统通知，并弹出向导。</li>
        <li><p><strong>插件长期启用</strong>：鼠标离线时卡片依旧在。</p><p>重新连上自动接管 &amp; 每只鼠标记住方案。</p></li>
        </ul>
        <h3>修复</h3>
        <ul><li>罗技插件在设备休眠 / 断连瞬间会被整块隐藏&#8212;现在不会了。</li></ul>
        """
        let parsed = ReleaseNotesParser.parse(html, version: "1.4.0")
        print("\nHTML 回归：主题「\(parsed.headline)」· 分组 \(parsed.sections.map(\.title)) · \(parsed.itemCount) 条")
        print("更新弹窗摘要：\(parsed.highlights())")
        dirty = parsed.allItems.contains {
            $0.detail.contains("<") || $0.detail.contains(">") || $0.title.contains("<")
        }
        print(dirty ? "✗ 仍有未处理的标签" : "✓ 没有残留标签")
    }
    exit(dirty ? 1 : 0)
}

/// 更新弹窗正文自检：用截图里那种 HTML 正文，确认弹窗里只剩干净的文案
if CommandLine.arguments.contains("--update-message") {
    let html = """
    <h2>Aurora v1.4.0</h2>
    <p><strong>存储、显示器与鼠标。</strong></p>
    <h3>新增</h3>
    <ul>
    <li><strong>罗技鼠标设置向导</strong>：检测到（疑似）罗技鼠标后发一条系统通知，并弹出向导。</li>
    <li><strong>插件长期启用</strong>：鼠标离线时卡片依旧在、开关保持开启。</li>
    <li><strong>按应用音量刻度</strong>：音量拖动条加上每 10% 一格的刻度。</li>
    <li><strong>显示器对齐 MonitorControl</strong>：DDC 按显示器真实量程换算。</li>
    <li><strong>多屏亮度联动</strong>：四档联动方式。</li>
    </ul>
    """
    let release = AuroraRelease(version: "1.4.0", tag: "v1.4.0", notes: html, publishedAt: nil,
                                asset: nil, assetName: nil, page: UpdateService.releasesPage)
    print(UpdateService.installSummary(release: release, currentVersion: "1.3.0", size: "42.1 MB"))
    exit(0)
}

/// 更新弹窗外观走查：用一段 HTML 正文把真实的 NSAlert 弹出来，只看样子
if CommandLine.arguments.contains("--update-alert-preview") {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let html = """
        <h2>Aurora v1.4.0</h2>
        <p><strong>存储、显示器与鼠标。</strong></p>
        <h3>新增</h3>
        <ul>
        <li><strong>罗技鼠标设置向导</strong>：检测到（疑似）罗技鼠标后发一条系统通知，并弹出向导。</li>
        <li><strong>插件长期启用</strong>：鼠标离线时卡片依旧在、开关保持开启。</li>
        <li><strong>按应用音量刻度</strong>：音量拖动条加上每 10% 一格的刻度。</li>
        <li><strong>显示器对齐 MonitorControl</strong>：DDC 按显示器真实量程换算。</li>
        <li><strong>多屏亮度联动</strong>：四档联动方式。</li>
        </ul>
        """
        let release = AuroraRelease(version: "1.4.0", tag: "v1.4.0", notes: html, publishedAt: nil,
                                    asset: nil, assetName: nil, page: UpdateService.releasesPage)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = TF("发现新版本 %@", release.version)
        alert.informativeText = UpdateService.installSummary(release: release, currentVersion: "1.3.0", size: "42.1 MB")
        alert.addButton(withTitle: T("立即更新"))
        alert.addButton(withTitle: T("稍后"))
        NSApp.activate(ignoringOtherApps: true)
        _ = alert.runModal()
    }
    exit(0)
}

if CommandLine.arguments.contains("--selftest") {
    var exitCode: Int32 = 0
    MainActor.assumeIsolated {
        exitCode = SelfTest.run()
    }
    print("")
    exit(exitCode)
}

MainActor.assumeIsolated {
    guard SingleInstance.acquire() else { exit(0) }
    let application = NSApplication.shared
    let delegate = AppDelegate()
    auroraDelegate = delegate
    application.delegate = delegate
    application.run()
}
