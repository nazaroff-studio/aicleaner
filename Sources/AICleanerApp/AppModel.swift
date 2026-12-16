import AICleanerCore
import AppKit
import Foundation

enum DiskState: Equatable {
    case notConfigured
    case ready(String)
    case unavailable(String)
}

struct DueItem: Identifiable, Hashable {
    let batchId: String
    let item: ManifestItem
    var id: String { "\(batchId)#\(item.id)" }
    static func == (a: DueItem, b: DueItem) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

@MainActor
final class AppModel: ObservableObject {
    // configuration
    @Published var config: Config? = Cleaner.loadConfig()
    @Published var disk: DiskState = .notConfigured
    @Published var hasAPIKey = Keychain.load() != nil

    // cleaning
    @Published var root: URL = Cleaner.defaultRoot
    @Published var useAI = false
    /// "Today" for scoring. Only the debug screenshot mode moves it (demo files are all brand new).
    var scanNow: Date?
    /// For items the user picked from "review"/"keep": leave a Finder alias in place (searchable, opens from quarantine).
    @Published var leaveLinks = UserDefaults.standard.object(forKey: "leaveLinks") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(leaveLinks, forKey: "leaveLinks")
            // Pre-ticked "review" items are only safe to move together with a link.
            let suggested = Cleaner.defaultSelection(assessments, withLinks: true)
                .subtracting(Cleaner.defaultSelection(assessments, withLinks: false))
            if leaveLinks { selected.formUnion(suggested) } else { selected.subtract(suggested) }
        }
    }
    @Published var assessments: [Assessment] = []
    @Published var selected: Set<String> = []
    @Published var lastScan: Date?
    @Published var aiNote: String?
    /// The folder shown in the "Спросить ИИ" window.
    @Published var askTarget: AskTarget?

    // navigation
    @Published var section: Section = .map  // the disk map opens first

    // disk map
    @Published var mapTree: DiskNode?
    @Published var mapStack: [DiskNode] = []      // drill-down path; the last one is shown
    @Published var mapForward: [DiskNode] = []
    @Published var mapScanning = false
    @Published var mapItems = 0
    @Published var mapBytes: Int64 = 0
    @Published var mapCurrent = ""
    @Published var mapStarted: Date?
    var mapProgress: DiskScanProgress?

    // quarantine
    @Published var batches: [Manifest] = []
    @Published var due: [DueItem] = []

    // activity
    @Published var busy: String?
    /// Live state of a transfer into the archive; nil when none is running.
    @Published var transfer: TransferMonitor.Snapshot?
    @Published var transferDetailed = UserDefaults.standard.bool(forKey: "transferDetailed") {
        didSet { UserDefaults.standard.set(transferDetailed, forKey: "transferDetailed") }
    }
    private var transferMonitor: TransferMonitor?
    func stopTransfer() { transferMonitor?.requestStop() }
    @Published var log: [String] = []
    @Published var alert: AlertInfo?

    struct AlertInfo: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    init() {
        refreshDisk()
        // Back in the app: the archive may have been changed from the terminal meanwhile.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshDisk() }
        }
    }

    /// Items archived before links came in pairs get them once, automatically (idempotent).
    /// Also keeps earlier archives' links alive. Runs on launch and whenever the app is activated.
    private var linksRunning = false
    private func upgradeLinksIfNeeded(_ s: QuarantineStore) {
        guard !linksRunning else { return }
        linksRunning = true
        Task {
            await Task.detached {
                Cleaner.refreshOtherArchives(s.config)
                if let r = try? s.upgradeLinks(), r.upgraded > 0 { NSLog("AICleaner: ссылки обновлены у \(r.upgraded) объектов") }
            }.value
            self.linksRunning = false
        }
    }

    /// Always the archive config as it is on disk now: the CLI (or another copy of the app) may have
    /// switched it — e.g. moved the archive into an image — while this window was open.
    var store: QuarantineStore? {
        syncConfig()
        return config.map { QuarantineStore(config: $0) }
    }

    func syncConfig() {
        guard let disk = Cleaner.loadConfig() else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        if config.flatMap({ try? enc.encode($0) }) != (try? enc.encode(disk)) { config = disk }
    }

    func refreshDisk() {
        guard let store else { disk = .notConfigured; return }
        do {
            let root = try store.prepareRoot(create: false)
            // remember the archive's own ID (configs from before it existed)
            if store.config.archiveID == nil, let id = QuarantineStore.archiveID(at: root), var c = Cleaner.loadConfig(),
               c.locationKey == store.config.locationKey {
                c.archiveID = id
                try? AppFiles.save(c, to: AppFiles.configURL)
                config = c
            }
            var free = (try? store.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
            if let image = store.config.containerImage,  // the image can only grow as far as the SSD allows
               let host = (try? URL(fileURLWithPath: image).deletingLastPathComponent()
                    .resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity {
                free = min(free ?? host, host)
            }
            disk = .ready(free.map { tr("свободно \(formatBytes(Int64($0)))", "free \(formatBytes(Int64($0)))") } ?? "")
            upgradeLinksIfNeeded(store)
        } catch {
            disk = .unavailable("\(error)")
        }
    }

    // MARK: selection helpers

    func assessments(_ v: Verdict) -> [Assessment] {
        assessments.filter { $0.verdict == v }.sorted { $0.item.size > $1.item.size }
    }

    var selectedAssessments: [Assessment] {
        assessments.filter { selected.contains($0.item.path) && $0.verdict != .protected }
    }

    var selectedSize: Int64 { selectedAssessments.reduce(0) { $0 + $1.item.size } }

    func toggle(_ a: Assessment) {
        guard a.verdict != .protected else { return }
        if selected.contains(a.item.path) { selected.remove(a.item.path) } else { selected.insert(a.item.path) }
    }

    func setAll(_ v: Verdict, _ on: Bool) {
        for a in assessments(v) where a.verdict != .protected {
            if on { selected.insert(a.item.path) } else { selected.remove(a.item.path) }
        }
    }

    // MARK: actions

    func chooseRoot() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = root
        p.prompt = tr("Сканировать эту папку", "Scan this folder")
        if p.runModal() == .OK, let u = p.url {
            root = u
            assessments = []
            selected = []
        }
    }

    func scan() async {
        syncConfig()
        guard let config, busy == nil else { return }
        busy = tr("Сканирую \(root.lastPathComponent)…", "Scanning \(root.lastPathComponent)…")
        defer { busy = nil }
        var advisor: Advisor?
        if useAI {
            if config.ai.provider == .api {
                guard let key = Keychain.load() ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] else {
                    alert = AlertInfo(title: tr("Нет ключа API", "No API key"), message: tr("Добавьте ключ Anthropic в настройках, выберите Codex/Claude CLI или выключите «Советы ИИ».", "Add an Anthropic key in Settings, choose Codex/Claude CLI, or turn off “AI advice”."))
                    return
                }
                advisor = ClaudeAdvisor(apiKey: key)
            } else {
                advisor = CLIAdvisor(settings: config.ai)
            }
            busy = tr("Сканирую и спрашиваю ИИ (\(config.ai.provider.title): имена, размеры, даты, состав папок)…", "Scanning and asking AI (\(config.ai.provider.title): names, sizes, dates, folder contents)…")
        }
        let root = self.root
        do {
            let now = scanNow ?? Date()
            let result = try await Task.detached { try await Cleaner.scan(root: root, config: config, now: now, advisor: advisor) }.value
            assessments = result.assessments
            selected = Cleaner.defaultSelection(result.assessments, withLinks: leaveLinks)
            lastScan = Date()
            aiNote = result.aiError.map { tr("ИИ недоступен — показан результат только по правилам (\($0))", "AI is unavailable — showing results from the rules only (\($0))") }
                ?? (advisor as? CLIAdvisor)?.lastUsed.map { tr("Советы ИИ: \($0)", "AI advice: \($0)") }
        } catch {
            alert = AlertInfo(title: tr("Не удалось просканировать", "Could not scan"), message: "\(error)")
        }
    }

    func quarantineSelected() async {
        guard let store, busy == nil else { return }
        let list = selectedAssessments
        guard !list.isEmpty else { return }
        busy = tr("Переношу \(list.count) объектов в архив…", "Moving \(list.count) \(list.count == 1 ? "item" : "items") to the archive…")
        defer { busy = nil }
        let root = self.root
        let leave = leaveLinks
        let lines = LineCollector()
        let mon = TransferMonitor()
        mon.onChange = { [weak self] snap in
            Task { @MainActor in if self?.transferMonitor === mon { self?.transfer = snap } }
        }
        transferMonitor = mon
        defer { transferMonitor = nil; transfer = nil }
        var store2 = QuarantineStore(config: store.config, log: { lines.add($0) })
        store2.monitor = mon
        let s = store2
        do {
            let (m, skipped) = try await Task.detached { () -> (Manifest, [String]) in
                let (fresh, skipped) = try Cleaner.revalidate(list, root: root)
                guard !fresh.isEmpty else { throw CleanerError.invalidState(tr("Все отмеченные файлы изменились после сканирования:\n", "All selected files changed after the scan:\n") + skipped.joined(separator: "\n")) }
                return (try s.quarantine(fresh, sourceRoot: root, leaveAlias: { leave && $0.verdict != .quarantine }).manifest, skipped)
            }.value
            log += lines.take()
            let ok = m.items.filter { $0.status == .quarantined }
            let failed = m.items.filter { $0.status == .failed }
            let moved = Set(ok.map(\.originalPath))
            assessments.removeAll { moved.contains($0.item.path) }
            selected.subtract(moved)
            var msg = tr("В архиве: \(ok.count) (\(formatBytes(ok.reduce(0) { $0 + $1.size }))). Удалятся навсегда не раньше \(Self.date.string(from: m.purgeAfter)).", "In the archive: \(ok.count) (\(formatBytes(ok.reduce(0) { $0 + $1.size }))). They will be deleted permanently no earlier than \(Self.date.string(from: m.purgeAfter)).")
            if !skipped.isEmpty { msg += tr("\n\nНе тронуты, потому что изменились после сканирования (\(skipped.count)):\n", "\n\nLeft alone because they changed after the scan (\(skipped.count)):\n") + skipped.map { "• " + $0 }.joined(separator: "\n") }
            if !failed.isEmpty { msg += tr("\n\nОставлены на месте (\(failed.count)):\n", "\n\nLeft in place (\(failed.count)):\n") + failed.map { "• \($0.name): \($0.note ?? "")" }.joined(separator: "\n") }
            let notStarted = mon.snapshot().rows.filter { $0.result == .skipped(tr("не начато — перенос остановлен", "not started — the move was stopped")) }
            if !notStarted.isEmpty { msg += tr("\n\nПеренос остановлен, не начаты (\(notStarted.count)) — они на месте и остались в списке.", "\n\nMoving was stopped, not started (\(notStarted.count)) — they are in place and still in the list.") }
            alert = AlertInfo(title: tr("Партия \(m.batchId)", "Batch \(m.batchId)"), message: msg)
        } catch {
            log += lines.take()
            alert = AlertInfo(title: tr("Перенос не выполнен", "Move failed"), message: "\(error)")
        }
        refreshDisk()
        reloadBatches()
    }

    func reloadBatches() {
        guard let store else { batches = []; due = []; return }
        do {
            batches = try store.batches().map(\.manifest).reversed()
        } catch {
            batches = []
            due = []
            return
        }
        // What is due uses the core's rules (incl. "6 months without use" for linked items) — off the main thread.
        let s = QuarantineStore(config: store.config)
        Task {
            let list = (try? await Task.detached { try s.duePurge() }.value) ?? []
            self.due = list.map { DueItem(batchId: $0.batchId, item: $0.item) }
            self.batches = (try? s.batches().map(\.manifest).reversed()) ?? self.batches  // notes written by duePurge
        }
    }

    func restore(batchId: String, ids: [Int]?) async {
        guard let store, busy == nil else { return }
        busy = tr("Возвращаю…", "Restoring…")
        defer { busy = nil }
        let lines = LineCollector()
        let s = QuarantineStore(config: store.config, log: { lines.add($0) })
        do {
            let done = try await Task.detached { () -> [ManifestItem] in
                var fb = AppFiles.load(Feedback.self, from: AppFiles.feedbackURL) ?? Feedback()
                let done = try s.restore(batchId: batchId, itemIds: ids, feedback: &fb)
                try AppFiles.save(fb, to: AppFiles.feedbackURL)
                return done
            }.value
            log += lines.take()
            let renamed = done.filter { $0.restoredTo != $0.originalPath }
            var msg = tr("Возвращено: \(done.count). Похожие файлы теперь будут предлагаться реже.", "Restored: \(done.count). Similar files will be suggested less often now.")
            if !renamed.isEmpty {
                msg += tr("\n\nНа старом месте уже было что-то с тем же именем, поэтому сохранено как:\n", "\n\nSomething with the same name was already in the old place, so it was saved as:\n")
                    + renamed.map { "• " + (($0.restoredTo ?? "") as NSString).lastPathComponent }.joined(separator: "\n")
            }
            alert = AlertInfo(title: tr("Готово", "Done"), message: msg)
        } catch {
            log += lines.take()
            alert = AlertInfo(title: tr("Не удалось вернуть", "Could not restore"), message: "\(error)")
        }
        reloadBatches()
        refreshDisk()
    }

    /// Deletes exactly the list the user confirmed.
    func purge(_ items: [DueItem]) async {
        guard let store, busy == nil else { return }
        busy = tr("Удаляю навсегда…", "Deleting permanently…")
        defer { busy = nil }
        let chosen = items.map { (batchId: $0.batchId, item: $0.item) }
        let s = QuarantineStore(config: store.config)
        do {
            let gone = try await Task.detached { try s.purge(chosen) }.value
            alert = AlertInfo(title: tr("Удалено навсегда", "Deleted permanently"), message: tr("\(gone.count) объектов, \(formatBytes(gone.reduce(0) { $0 + $1.item.size })).", "\(gone.count) \(gone.count == 1 ? "item" : "items"), \(formatBytes(gone.reduce(0) { $0 + $1.item.size }))."))
        } catch {
            alert = AlertInfo(title: tr("Удаление не выполнено", "Deletion failed"), message: "\(error)")
        }
        reloadBatches()
        refreshDisk()
    }

    func chooseQuarantineFolder(retention: Int) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = tr("Хранить архив здесь", "Keep the archive here")
        p.message = tr("Любая папка или диск: внешний SSD, сетевой диск, облако (Google Drive, Dropbox, iCloud Drive…).", "Any folder or disk: an external SSD, a network disk, a cloud (Google Drive, Dropbox, iCloud Drive…).")
        guard p.runModal() == .OK, let u = p.url else { return }
        confirmArchiveLocation(u, retention: retention)
    }

    /// "Архив в облако": a folder "AICleaner Archive" inside the chosen cloud service.
    func chooseCloudArchive(_ cloud: URL, name: String, retention: Int) {
        guard let u = Cleaner.archiveFolder(inCloud: cloud) else {
            alert = AlertInfo(title: tr("Не нашёл «Мой диск» в \(name)", "Could not find “My Drive” in \(name)"),
                              message: tr("Выберите папку внутри «Мой диск» вручную: Настройки → «Сменить папку…».", "Choose a folder inside “My Drive” yourself: Settings → “Change folder…”."))
            return
        }
        confirmArchiveLocation(u, retention: retention, title: tr("Хранить архив в \(name)?", "Keep the archive in \(name)?"))
    }

    /// Explains a cloud service that is not installed and offers its download page.
    func explainMissingCloud(_ name: String, install: URL) {
        let a = NSAlert()
        a.messageText = tr("\(name) не подключён к этому Mac", "\(name) is not connected to this Mac")
        a.informativeText = tr("Установите приложение \(name) для компьютера и войдите в аккаунт. Оно создаст папку в Finder (раздел «Места»), и \(name) появится здесь: в меню «Папка», на карте диска и в «Где хранить архив».", "Install the \(name) desktop app and sign in. It creates a folder in Finder (under “Locations”), and \(name) will show up here: in the “Folder” menu, on the Disk Map and in “Where to keep the archive”.")
        a.addButton(withTitle: tr("Открыть страницу загрузки", "Open the download page"))
        a.addButton(withTitle: tr("Закрыть", "Close"))
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(install) }
    }

    func confirmArchiveLocation(_ u: URL, retention: Int, title: String? = nil) {
        // Explain what will happen on this particular disk before creating anything.
        let plan = Cleaner.plan(for: u, current: config)
        if let other = plan.foreignOwner {
            alert = AlertInfo(title: tr("Это архив другого компьютера", "This is another computer's archive"), message: tr("«\(u.lastPathComponent)» принадлежит Mac «\(other)». Выберите сам диск или папку на нём — программа заведёт там свой архив «\(Cleaner.machineArchiveName())».", "“\(u.lastPathComponent)” belongs to the Mac “\(other)”. Choose the disk itself or a folder on it — the app will create its own archive “\(Cleaner.machineArchiveName())” there."))
            return
        }
        let a = NSAlert()
        a.messageText = title ?? tr("Хранить архив в «\(u.lastPathComponent)»?", "Keep the archive in “\(u.lastPathComponent)”?")
        switch plan.kind {
        case .image:
            a.informativeText = (plan.reusesExistingImage ? tr("Здесь уже есть образ архива — подключу его.", "There is already an archive disk image here — it will be attached.") :
                tr("Этот диск в формате, где мелкие файлы занимают много места и теряют свойства macOS. Архив будет храниться внутри образа APFS «\(plan.image?.lastPathComponent ?? Cleaner.imageFileName())» в этой папке: он растёт по мере заполнения и подключается сам.", "This disk uses a format where small files take a lot of space and lose macOS properties. The archive will be kept inside the APFS disk image “\(plan.image?.lastPathComponent ?? Cleaner.imageFileName())” in this folder: it grows as it fills and attaches by itself."))
        case .cloud:
            a.informativeText = tr("Это облачная папка. Файлы переносятся с проверкой копии и выгружаются в облако; место на Mac освободится, когда облако выгрузит их (дальше — только онлайн). Для возврата нужен интернет.", "This is a cloud folder. Files are moved with copy verification and uploaded to the cloud; space on the Mac is freed once the cloud has uploaded them (after that they are online only). Restoring needs internet.")
        case .plain:
            a.informativeText = plan.existingPlainBatches > 0
                ? tr("Здесь уже есть архив (\(plan.existingPlainBatches) партий) — подключу его как есть.", "There is already an archive here (\(plan.existingPlainBatches) batches) — it will be used as is.")
                : tr("Архив будет обычной папкой «\(plan.folder.lastPathComponent)» на этом диске.", "The archive will be a regular folder “\(plan.folder.lastPathComponent)” on this disk.")
        }
        if plan.machineScoped {
            let others = Cleaner.machineArchives(in: plan.kind == .image ? plan.folder : plan.folder.deletingLastPathComponent())
                .values.filter { !$0.isThis() }.map(\.label).sorted()
            a.informativeText += tr("\n\nДиском могут пользоваться несколько компьютеров: у этого Mac («\(Cleaner.machineName)», ID \(Cleaner.machineID)) свой архив — имя начинается с имени Mac, а узнаётся он по ID.", "\n\nSeveral computers can use this disk: this Mac (“\(Cleaner.machineName)”, ID \(Cleaner.machineID)) has its own archive — its name starts with the Mac's name, and it is recognized by the ID.")
                + (others.isEmpty ? "" : tr(" Здесь уже есть архивы: \(others.joined(separator: ", ")) — их программа не трогает.", " Archives already here: \(others.joined(separator: ", ")) — the app leaves them alone."))
        }
        let kept = batches.reduce(0) { $0 + $1.items.filter { $0.status == .quarantined }.count }
        if kept > 0, let c = config, URL(fileURLWithPath: c.containerImage ?? c.quarantineRoot).standardizedFileURL.path
            != (plan.image ?? plan.folder).standardizedFileURL.path {
            a.informativeText += tr("\n\nТекущий архив (\(kept) объектов) останется где есть, файлы никуда не денутся. Ссылки на них работают, пока его диск подключён (образ программа подключит сама). Новые партии пойдут сюда; вернуть или удалить файлы из прежнего архива можно, снова выбрав его.", "\n\nThe current archive (\(kept) items) stays where it is, and its files are not touched. Links to them work while its disk is connected (the app attaches a disk image by itself). New batches will go here; to restore or delete files from the previous archive, choose it again.")
        }
        a.addButton(withTitle: tr("Хранить здесь", "Keep here"))
        a.addButton(withTitle: tr("Отмена", "Cancel"))
        if a.runModal() == .alertFirstButtonReturn { applySetup(u, retention: retention) }
    }

    // MARK: archive image migration (for archives already on exFAT etc.)

    /// The current archive is a plain folder on a disk where an image would be much more compact.
    var canMoveArchiveIntoImage: Bool {
        guard let c = config, c.containerImage == nil, !batches.isEmpty else { return false }
        return Cleaner.recommendedStorage(for: URL(fileURLWithPath: c.quarantineRoot)) == .image
    }

    func moveArchiveIntoImage() async {
        syncConfig()
        guard let c = config, busy == nil else { return }
        let host = URL(fileURLWithPath: c.quarantineRoot).deletingLastPathComponent()
        let image = host.appendingPathComponent(Cleaner.imageFileName())
        busy = tr("Переношу архив в образ APFS и сверяю каждый файл…", "Moving the archive into an APFS disk image and verifying each file…")
        defer { busy = nil }
        do {
            let report = try await Task.detached { () -> ArchiveMigration.Report in
                if !FileManager.default.fileExists(atPath: image.path) { try ArchiveImage.create(at: image, volumeName: Cleaner.machineArchiveName()) }
                let mp = try ArchiveImage.mountPoint(of: image) ?? ArchiveImage.attach(image)
                var n = c
                n.containerImage = image.path
                n.containerSubpath = "Archive"
                n.quarantineRoot = mp.appendingPathComponent("Archive").path
                n.volumeUUID = QuarantineStore.volumeUUID(of: mp)
                return try ArchiveMigration.migrate(from: QuarantineStore(config: c), to: QuarantineStore(config: n), newConfig: n)
            }.value
            config = Cleaner.loadConfig()
            alert = report.problems.isEmpty
                ? AlertInfo(title: tr("Архив перенесён в образ", "Archive moved into the disk image"), message: tr("Сверено \(report.items) объектов (\(formatBytes(report.bytes))), ссылок перенаправлено: \(report.linksRepointed). Старые копии не тронуты — удалите их в Настройках, когда убедитесь, что всё открывается.", "Verified \(report.items) items (\(formatBytes(report.bytes))), links redirected: \(report.linksRepointed). The old copies are untouched — delete them in Settings once you are sure everything opens."))
                : AlertInfo(title: tr("Перенос не завершён — ничего не переключено", "Move not finished — nothing was switched"), message: report.problems.prefix(10).joined(separator: "\n"))
        } catch {
            alert = AlertInfo(title: tr("Перенос не выполнен", "Move failed"), message: "\(error)")
        }
        refreshDisk()
        reloadBatches()
    }

    /// Deletes the pre-image archive only after every item is re-verified against the image.
    func removePreviousArchive() async {
        syncConfig()
        guard let c = config, let prev = c.previousArchiveRoot, busy == nil else { return }
        busy = tr("Сверяю каждый файл с образом…", "Verifying each file against the disk image…")
        defer { busy = nil }
        let store = QuarantineStore(config: c)
        do {
            let (n, bytes) = try await Task.detached {
                try ArchiveMigration.removeOld(oldRoot: URL(fileURLWithPath: prev), newStore: store, apply: true)
            }.value
            var nc = Cleaner.loadConfig() ?? c
            nc.previousArchiveRoot = nil
            try AppFiles.save(nc, to: AppFiles.configURL)
            config = nc
            alert = AlertInfo(title: tr("Старый архив удалён", "Old archive deleted"), message: tr("Все \(n) объектов (\(formatBytes(bytes))) есть в образе и совпадают байт в байт.", "All \(n) items (\(formatBytes(bytes))) are in the disk image and match byte for byte."))
        } catch {
            alert = AlertInfo(title: tr("Старый архив НЕ удалён", "Old archive NOT deleted"), message: "\(error)")
        }
        refreshDisk()
    }

    // MARK: cloud

    var selectedFreeUp: [Assessment] { selectedAssessments.filter(Cleaner.canFreeUp) }

    func freeUpSelected() async {
        let list = selectedFreeUp
        guard !list.isEmpty, busy == nil else { return }
        busy = tr("Освобождаю место на Mac (файлы остаются в облаке)…", "Freeing up space on the Mac (files stay in the cloud)…")
        defer { busy = nil }
        let r = await Task.detached { Cleaner.freeUpCloudSpace(list) }.value
        var msg = tr("Освобождено ≈ \(formatBytes(r.freed)) (\(r.done.count) объектов). В облаке всё на месте и скачается при открытии.", "Freed ≈ \(formatBytes(r.freed)) (\(r.done.count) items). Everything is in the cloud and will download when opened.")
        if !r.failed.isEmpty { msg += tr("\n\nНе получилось (\(r.failed.count)):\n", "\n\nFailed (\(r.failed.count)):\n") + r.failed.prefix(8).map { "• " + $0 }.joined(separator: "\n") }
        alert = AlertInfo(title: tr("Место на Mac", "Space on the Mac"), message: msg)
        await scan()
    }

    func setRoot(_ u: URL) {
        root = u
        assessments = []
        selected = []
    }

    func applySetup(_ url: URL, retention: Int) {
        do {
            syncConfig()
            config = try Cleaner.setup(quarantine: url, retentionDays: retention, keeping: config)
            refreshDisk()
            reloadBatches()
        } catch {
            alert = AlertInfo(title: tr("Не удалось настроить архив", "Could not set up the archive"), message: "\(error)")
        }
    }

    func savePolicy(_ policy: Policy, retention: Int, offloadIdleDays: Int) {
        syncConfig()  // only the edited fields change; everything else stays as on disk
        guard var c = config else { return }
        c.policy = policy
        c.retentionDays = max(7, retention)
        c.offloadIdleDays = max(30, offloadIdleDays)
        do {
            try AppFiles.save(c, to: AppFiles.configURL)
            config = c
        } catch {
            alert = AlertInfo(title: tr("Не удалось сохранить", "Could not save"), message: "\(error)")
        }
    }

    func saveAI(_ ai: AISettings) {
        syncConfig()
        guard var c = config else { return }
        c.ai = ai
        do {
            try AppFiles.save(c, to: AppFiles.configURL)
            config = c
        } catch {
            alert = AlertInfo(title: tr("Не удалось сохранить", "Could not save"), message: "\(error)")
        }
    }

    func saveKey(_ key: String) {
        Keychain.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        hasAPIKey = Keychain.load() != nil
    }

    // MARK: disk map

    /// Deep Scan: measure everything at once instead of stopping at 80 % of the volume.
    @Published var mapDeep = UserDefaults.standard.bool(forKey: "mapDeep") {
        didSet { UserDefaults.standard.set(mapDeep, forKey: "mapDeep") }
    }
    @Published var mapStatus: SmartMapScan.Status?
    var mapEngine: SmartMapScan?

    /// The map appears at once from memory (if this place was scanned before) and fills in as folders
    /// are measured: caches and folders cleaned before first, then the biggest ones.
    func scanMap(_ url: URL) async {
        guard !mapScanning else { return }
        let progress = DiskScanProgress()
        let engine = SmartMapScan(root: url, priorityPaths: SmartMapScan.priorityPaths(archive: config), progress: progress)
        mapEngine = engine
        mapTree = nil
        mapStack = []
        mapForward = []
        mapStatus = nil
        let deep = mapDeep
        await runMap(engine) { engine.run(deep: deep) }
    }

    /// "Досчитать остальное" after a scan stopped at the coverage target.
    func continueMap() async {
        guard !mapScanning, let engine = mapEngine else { return }
        await runMap(engine) { engine.runRest() }
    }

    private func runMap(_ engine: SmartMapScan, _ work: @escaping @Sendable () -> (DiskNode, SmartMapScan.Status)) async {
        let progress = engine.progress
        mapProgress = progress
        mapScanning = true
        mapItems = 0
        mapBytes = 0
        mapCurrent = engine.root
        mapStarted = Date()
        engine.onUpdate = { [weak self] tree, st in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyMap(tree, st) } }
        }
        let poller = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.mapItems = progress.items
                self?.mapBytes = progress.bytes
                let c = progress.current
                if !c.isEmpty { self?.mapCurrent = c }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let (tree, st) = await Task.detached(priority: .userInitiated) { work() }.value
        poller.cancel()
        engine.onUpdate = nil
        mapScanning = false
        mapProgress = nil
        mapItems = progress.items
        applyMap(tree, st)
    }

    /// Show a new copy of the map, keeping the folder the user is looking at.
    func applyMap(_ tree: DiskNode, _ st: SmartMapScan.Status) {
        let paths = mapStack.map(\.path)
        mapTree = tree
        let stack = paths.compactMap { tree.find($0) }
        mapStack = stack.isEmpty ? [tree] : stack
        mapForward = []
        mapStatus = st
        mapBytes = tree.size
    }

    func stopMap() { mapProgress?.cancel() }

    var mapCurrentNode: DiskNode? { mapStack.last }

    func openMap(_ node: DiskNode) {
        guard node.isDirectory, !node.children.isEmpty || node.otherSize > 0 else { return }
        mapStack.append(node)
        mapForward = []
    }

    func mapBack() {
        guard mapStack.count > 1 else { return }
        mapForward.append(mapStack.removeLast())
    }

    func mapGoForward() {
        guard let n = mapForward.popLast() else { return }
        mapStack.append(n)
    }

    func mapJump(to node: DiskNode) {
        guard let i = mapStack.firstIndex(where: { $0 === node }) else { return }
        mapForward = Array(mapStack[(i + 1)...].reversed())
        mapStack.removeSubrange((i + 1)...)
    }

    /// Why a folder from the map cannot be cleaned (nil if it can).
    func cleanBlockReason(_ node: DiskNode) -> String? {
        guard node.isDirectory else { return tr("это файл, а не папка", "this is a file, not a folder") }
        do { try Safety.checkRoot(URL(fileURLWithPath: node.path)); return nil }
        catch { return "\(error)" }
    }

    /// Hand a folder from the map over to "Очистка" and scan it right away.
    func cleanFromMap(_ node: DiskNode) {
        if let why = cleanBlockReason(node) {
            alert = AlertInfo(title: tr("Эту папку чистить нельзя", "This folder cannot be cleaned"), message: why)
            return
        }
        root = URL(fileURLWithPath: node.path)
        assessments = []
        selected = []
        section = .clean
        Task { await scan() }
    }

    static let date: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: tr("ru_RU", "en_US"))
        f.dateFormat = "d MMMM yyyy"
        return f
    }()
}

/// Collects log lines from a background task.
final class LineCollector: @unchecked Sendable {
    private var lines: [String] = []
    private let lock = NSLock()
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    func take() -> [String] { lock.lock(); defer { lines = []; lock.unlock() }; return lines }
}
