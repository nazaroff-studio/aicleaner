import AICleanerCore
import AppKit
import SwiftUI

@main
struct AICleanerApp: App {
    @StateObject private var model = AppModel()
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        WindowGroup("AICleaner") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
        Settings {
            SettingsView().environmentObject(model).frame(width: 560)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        #if DEBUG
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            let dir = CommandLine.arguments[i + 1]
            Task { @MainActor in await Snapshot.run(dir: dir) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--marketing"), i + 1 < CommandLine.arguments.count {
            let dir = CommandLine.arguments[i + 1]
            Task { @MainActor in await Snapshot.marketing(dir: dir) }
            return
        }
        #endif
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !CommandLine.arguments.contains("--snapshot") && !CommandLine.arguments.contains("--marketing")
    }
}

enum Section: String, CaseIterable, Identifiable {
    case map, clean, quarantine, settings
    var title: String {
        switch self {
        case .map: return tr("Карта диска", "Disk Map")
        case .clean: return tr("Очистка", "Cleanup")
        case .quarantine: return tr("Архив", "Archive")
        case .settings: return tr("Настройки", "Settings")
        }
    }
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .clean: return "sparkles"
        case .map: return "circle.hexagongrid"
        case .quarantine: return "archivebox"
        case .settings: return "gearshape"
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    private var section: Section { model.section }

    var body: some View {
        NavigationSplitView {
            // Plain buttons instead of List(selection:): the selection binding was not delivered
            // reliably on macOS, which made the sidebar ignore clicks.
            List {
                ForEach(Section.allCases) { s in
                    SidebarRow(section: s, selected: section == s,
                               badge: s == .quarantine ? model.due.count : 0) { model.section = s }
                }
            }
            .glassList()
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .bottom) { DiskBadge().padding(10) }
        } detail: {
            Group {
                switch section {
                case .clean: CleanView()
                case .map: DiskMapView()
                case .quarantine: QuarantineView()
                case .settings: ScrollView { SettingsView().padding(24) }.navigationTitle(tr("Настройки", "Settings"))
                }
            }
            .id(section)  // macOS: force the detail column to rebuild when the sidebar selection changes
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(GlassBackground())
            .overlay {
                if let t = model.transfer { TransferOverlay(t: t) }
                else if let b = model.busy { BusyOverlay(text: b) }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.ember)
        .onChange(of: model.section) { new in
            #if DEBUG
            if CommandLine.arguments.contains("--snapshot") { Snapshot.say("section → \(new.rawValue)") }
            #endif
        }
        .sheet(item: $model.askTarget) { t in AskView(target: t).environmentObject(model) }
        .alert(item: $model.alert) { a in
            Alert(title: Text(a.title), message: Text(a.message), dismissButton: .default(Text("OK")))
        }
        .onAppear { model.refreshDisk(); model.reloadBatches() }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didMountNotification)) { _ in model.refreshDisk(); model.reloadBatches() }
        .onReceive(NotificationCenter.default.publisher(for: NSWorkspace.didUnmountNotification)) { _ in model.refreshDisk(); model.reloadBatches() }
    }
}

struct SidebarRow: View {
    let section: Section
    let selected: Bool
    let badge: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .frame(width: 20)
                    .foregroundStyle(selected ? Color.white : Theme.ember)
                Text(section.title)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                Spacer()
                if badge > 0 {
                    Text("\(badge)").font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.red))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? LinearGradient(colors: [Theme.ember.opacity(0.85), Theme.rose.opacity(0.65)], startPoint: .leading, endPoint: .trailing)
                                   : LinearGradient(colors: [.clear], startPoint: .leading, endPoint: .trailing))
            )
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(selected ? 0.25 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
        .listRowSeparator(.hidden)
    }
}

struct DiskBadge: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold))
                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.10)))
    }
    var icon: String {
        switch model.disk {
        case .ready: return "externaldrive.fill.badge.checkmark"
        case .unavailable: return "externaldrive.badge.xmark"
        case .notConfigured: return "externaldrive.badge.questionmark"
        }
    }
    var color: Color {
        switch model.disk {
        case .ready: return .green
        case .unavailable: return .red
        case .notConfigured: return .orange
        }
    }
    var title: String {
        switch model.disk {
        case .ready: return tr("Архив подключён", "Archive connected")
        case .unavailable: return tr("Диск архива недоступен", "Archive disk unavailable")
        case .notConfigured: return tr("Архив не настроен", "Archive not set up")
        }
    }
    var detail: String {
        switch model.disk {
        case .ready(let s):
            // For an image archive show the physical disk it lives on.
            let path = model.config.map { $0.containerImage ?? $0.quarantineRoot } ?? ""
            let disk = URL(fileURLWithPath: path).pathComponents.dropFirst(2).first ?? ""
            let name = model.config?.containerImage != nil ? tr("\(disk) · образ APFS", "\(disk) · APFS disk image") : disk
            return [name, s].filter { !$0.isEmpty }.joined(separator: " · ")
        case .unavailable: return tr("Подключите диск — пока он отключён, ничего не переносится и не удаляется", "Connect the disk — while it is disconnected, nothing is moved or deleted")
        case .notConfigured: return tr("Выберите папку в Настройках", "Choose a folder in Settings")
        }
    }
}

struct BusyOverlay: View {
    let text: String
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(text).font(.headline)
                Text(tr("Оригиналы удаляются только после проверки копии", "Originals are deleted only after the copy is verified")).font(.caption).foregroundStyle(.secondary)
            }
            .padding(28)
            .background(RoundedRectangle(cornerRadius: 16).fill(.background).shadow(radius: 20))
        }
    }
}

extension Verdict {
    var title: String {
        switch self {
        case .quarantine: return tr("В архив", "Archive")
        case .review: return tr("Посмотреть самому", "Review yourself")
        case .keep: return tr("Оставить", "Keep")
        case .protected: return tr("Защищено — не трогаю", "Protected — left alone")
        }
    }
    var subtitle: String {
        switch self {
        case .quarantine: return tr("Очевидно не нужно: установщики, дубликаты, недокачанное", "Clearly not needed: installers, duplicates, unfinished downloads")
        case .review: return tr("Давно не открывалось, но может быть важным — решите сами", "Not opened for a long time, but may matter — you decide")
        case .keep: return tr("Используется недавно", "Used recently")
        case .protected: return tr("iCloud, открытые сейчас проекты, медиатеки, ссылки", "iCloud, projects open now, media libraries, links")
        }
    }
    var color: Color {
        switch self {
        case .quarantine: return .orange
        case .review: return .blue
        case .keep: return .gray
        case .protected: return .green
        }
    }
    var icon: String {
        switch self {
        case .quarantine: return "archivebox.fill"
        case .review: return "eye.fill"
        case .keep: return "checkmark.circle.fill"
        case .protected: return "lock.shield.fill"
        }
    }
}

func revealInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
}

#if DEBUG
/// Debug-only: renders each screen with live data into PNGs (no screen-recording permission needed).
@MainActor
enum Snapshot {
    static func say(_ s: String) { FileHandle.standardError.write(Data("[snapshot] \(s)\n".utf8)) }

    static func run(dir: String) async {
        say("start")
        NSApp.setActivationPolicy(.regular)
        for w in NSApp.windows { w.orderOut(nil) }
        let model = AppModel()
        model.refreshDisk()
        model.reloadBatches()
        say("disk: \(model.disk), batches: \(model.batches.count)")
        await model.scan()
        say("scanned: \(model.assessments.count), alert: \(model.alert?.message ?? "-")")
        for a in model.assessments(.review) where !model.selected.contains(a.item.path) {
            say("  not ticked: \(a.item.name) — \(a.reasons.suffix(2).joined(separator: " | "))")
        }
        say("pre-ticked: \(model.selectedAssessments.count) items, \(formatBytes(model.selectedSize)) (links \(model.leaveLinks ? "on" : "off")); of them review: \(model.selectedAssessments.filter { $0.verdict == .review }.count)")
        model.alert = nil
        let size = NSSize(width: 1180, height: 760)
        // start screen first
        model.section = .map
        do {
            let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
            let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            win.contentView = host
            win.makeKeyAndOrderFront(nil)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(win.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("0-map-start.png"))
            }
            win.orderOut(nil)
        }
        let mapRoot = ProcessInfo.processInfo.environment["AICLEANER_MAPROOT"].map { URL(fileURLWithPath: $0) } ?? Cleaner.defaultRoot
        say("map scan of \(mapRoot.path)…")
        await model.scanMap(mapRoot)
        say("map: \(model.mapTree?.children.count ?? -1) bubbles, \(formatBytes(model.mapTree?.size ?? 0))")
        for (name, section) in [("1-clean", Section.clean), ("2-quarantine", .quarantine), ("3-settings", .settings), ("7-map", .map)] {
            model.section = section
            let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
            let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                               backing: .buffered, defer: false)
            win.title = "AICleaner"
            win.contentView = host
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            say("render \(name)")
            // A process may capture its own windows without the screen-recording permission.
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(win.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                let rep = NSBitmapImageRep(cgImage: cg)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
            } else { say("capture failed") }
            win.orderOut(nil)
        }
        // drill into the largest bubble
        if let first = model.mapTree?.children.first(where: { $0.isDirectory }) {
            model.section = .map
            model.openMap(first)
            let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
            let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            win.contentView = host
            win.makeKeyAndOrderFront(nil)
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(win.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("8-map-drill.png"))
            }
            say("drilled into \(first.name): \(model.mapCurrentNode?.children.count ?? 0) bubbles")
            win.orderOut(nil)
            model.mapBack()
        }
        model.section = .clean
        // Real click test: open on "Очистка", click every sidebar row.
        let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard let table = findTable(in: host) else { say("sidebar table not found"); exit(1) }
        for (row, name) in [(1, "4-click-clean"), (2, "5-click-archive"), (3, "5b-click-settings"), (0, "6-click-map")] {
            let r = table.rect(ofRow: row)
            let p = table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
            say("row \(row) rect \(r) → window point \(p), hit row \(table.row(at: table.convert(p, from: nil))), hit view \(String(describing: type(of: win.contentView!.hitTest(p) ?? NSView())))")
            func ev(_ t: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            // mouseDown runs a tracking loop that waits for mouseUp, so queue the up first.
            if let up = ev(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
            if let down = ev(.leftMouseDown) { NSApp.sendEvent(down) }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            say("clicked row \(row) → table selected row \(table.selectedRow), window title: \(win.title)")
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(win.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
            }
        }
        exit(0)
    }

    static func findTable(in v: NSView) -> NSTableView? {
        if let t = v as? NSTableView, t.numberOfRows == Section.allCases.count { return t }
        for s in v.subviews { if let t = findTable(in: s) { return t } }
        return nil
    }
}
extension Snapshot {
    /// Debug-only: screenshots for the README and the site, from a demo folder (no personal data).
    ///   AICLEANER_HOME=<demo settings> AICLEANER_SNAPSHOT_ROOT=<demo Downloads> AICLEANER_MAPROOT=<demo home>
    ///   AICLEANER_LANG=en|ru  AICleaner --marketing <dir>
    /// The demo settings point the archive at a separate demo disk, so the move shown is a real one.
    static func marketing(dir: String) async {
        let env = ProcessInfo.processInfo.environment
        let lang = L10n.language.rawValue
        NSApp.setActivationPolicy(.regular)
        for w in NSApp.windows { w.orderOut(nil) }
        Safety.recentlyWritten = 0  // demo files were all created just now
        let model = AppModel()
        model.transferDetailed = true
        if let r = env["AICLEANER_SNAPSHOT_ROOT"] { model.root = URL(fileURLWithPath: r) }
        model.useAI = env["AICLEANER_SNAPSHOT_AI"] == "1"
        if let days = env["AICLEANER_SNAPSHOT_DAYS"].flatMap(Double.init) { model.scanNow = Date().addingTimeInterval(days * 86_400) }
        model.refreshDisk()
        model.reloadBatches()
        let size = NSSize(width: 1180, height: 760)
        let host = NSHostingView(rootView: RootView().environmentObject(model).frame(width: size.width, height: size.height))
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        win.title = "AICleaner"
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        func shoot(_ name: String, wait: Double = 2.0) async {
            // in front, or Stage Manager draws the window tilted in its side strip
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(win.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(lang).png"))
                say("shot \(name)-\(lang)")
            } else { say("capture failed: \(name)") }
        }
        model.section = .clean
        await model.scan()
        model.alert = nil
        await shoot("clean")
        if let mapRoot = env["AICLEANER_MAPROOT"].map({ URL(fileURLWithPath: $0) }) {
            model.section = .map
            await model.scanMap(mapRoot)
            await shoot("map", wait: 2.5)
            if let big = model.mapTree?.children.first(where: { $0.isDirectory }) {
                model.openMap(big)
                await shoot("map-drill", wait: 2.5)
                model.mapBack()
            }
        }
        model.section = .settings
        await shoot("settings")
        // a real move into the demo archive disk, caught while several threads work
        model.section = .clean
        let move = Task { await model.quarantineSelected() }
        var best = 0
        var began = false
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if let t = model.transfer, t.processed >= 1, t.lanes.count > best {
                best = t.lanes.count
                await shoot("transfer", wait: 0.05)  // the moment with the most threads at work
            }
            if model.busy != nil { began = true }
            if began, model.busy == nil { break }
        }
        say("transfer: up to \(best) threads caught")
        await move.value
        model.alert = nil
        model.section = .quarantine
        model.reloadBatches()
        await shoot("archive", wait: 2.5)
        exit(0)
    }
}
#endif
