import AICleanerCore
import Foundation

let usage = tr("""
aiclean — чистка с архивом вместо корзины

  aiclean setup --quarantine <папка> [--retention <дней>]
        Куда складывать архив: любая папка или диск. На exFAT/FAT/NTFS/сетевых дисках архив
        автоматически хранится в образе APFS; облачные папки (Google Drive, Dropbox, iCloud…) поддерживаются.
        Диск запоминается по UUID: если подключить другой, программа откажется писать.
  aiclean scan [--root <папка>] [--ai] [--all]
        Только смотрит и показывает кандидатов. Ничего не меняет.
  aiclean quarantine [--root <папка>] [--ai] [--links] [--apply]
        Без --apply — показывает план. С --apply — переносит в архив (копия → проверка → удаление оригинала).
        --links: на старом месте оставить символическую ссылку (работает в Терминале и IDE),
        а рядом — ссылку Finder «<имя> (архив)» (её находит поиск, двойной щелчок открывает файл из архива);
        такие файлы удаляются, только если к ним не обращались 180 дней (настраивается).
  aiclean archive <папка|файл>… [--apply]
        Перенести в архив именно эти объекты (ваш выбор — например, брошенный или переданный проект).
        Без --apply — показывает план. Защищённое не переносится.
  aiclean list                         партии архива и что в них
  aiclean links                        добавить символические ссылки к старым архивам (безопасно повторять)
  aiclean map [--root <папка>|--mac] [--deep]   карта диска: что сколько занимает (только чтение)
        Помнит прошлые сканы: сначала пересчитывает кэши, очищенные раньше и самые крупные папки и
        останавливается, когда пересчитано 80% объёма; --deep — досчитать всё.
  aiclean archive-image --on <диск> [--apply]       перенести архив в APFS-образ на этом диске
  aiclean archive-image --remove-old <папка> [--apply]  удалить старый архив после сверки с образом
  aiclean archive-image --machine-name [--apply]  назвать образ по этому Mac («<имя Mac> · <ID> — AICleaner Archive»)
        На общем диске (внешний SSD, сеть, облако) у каждого Mac свой архив: имя начинается с имени Mac,
        а узнаётся архив по ID машины (хеш аппаратного UUID) — переименование Mac или одинаковые имена не мешают.
  aiclean find <текст>                 найти файл в архиве по имени
  aiclean restore <партия> <номера…>   вернуть файлы на исходное место
  aiclean restore <партия> --all       вернуть всю партию
  aiclean purge [--apply] [--yes]      удалить навсегда то, у чего истёк срок хранения в архиве

  Git-проекты (папка с .git) можно перенести в архив целиком — с историей и незакоммиченным. На месте
  остаётся заглушка с README/AGENTS.md/CLAUDE.md (где проект, как вернуть); реестр всех таких проектов —
  ~/Library/Application Support/AICleaner/archived-projects.md. Не переносятся: открытые сейчас, с
  автозапуском, с git worktree в других папках. Проект сам не отмечается — только вашим выбором.
  aiclean judge <папка|файл>… [--provider codex|claude|api] [--json]
        ИИ решает, можно ли убрать папку: удалить (воссоздаётся командой — node_modules, кэши, сборки),
        в архив, посмотреть самому или оставить. Только смотрит, ничего не меняет.

  aiclean ask <папка|файл> [вопрос…] [--provider codex|claude]
        Спросить ИИ про папку: что это, когда ей пользовались, кто от неё зависит (открытые файлы,
        автозапуск, программа-владелец, git) и что будет, если перенести её в архив. Только смотрит.

  --root по умолчанию ~/Downloads. --ai и judge отправляют ИИ только метаданные: имя, путь от ~,
  тип, размер, возраст, а для папок — имена верхних элементов и частоты расширений (без содержимого).
  ИИ по умолчанию — Codex CLI через уже вошедший аккаунт ~/.codex (несколько — в Настройках, по очереди; без ключа API).
  --provider claude — Claude Code CLI (профиль ~/.claude); api — ключ ANTHROPIC_API_KEY.
""", """
aiclean — cleanup with an archive instead of the Trash

  aiclean setup --quarantine <folder> [--retention <days>]
        Where to keep the archive: any folder or disk. On exFAT/FAT/NTFS/network disks the archive
        is kept in an APFS disk image automatically; cloud folders (Google Drive, Dropbox, iCloud…) are supported.
        The disk is remembered by UUID: if another disk is connected, the program refuses to write.
  aiclean scan [--root <folder>] [--ai] [--all]
        Only looks and shows candidates. Changes nothing.
  aiclean quarantine [--root <folder>] [--ai] [--links] [--apply]
        Without --apply it shows the plan. With --apply it moves items to the archive (copy → verify → delete the original).
        --links: leave a symbolic link in the old place (works in Terminal and IDEs),
        and next to it a Finder alias "<name> (архив)" (Spotlight finds it, a double click opens the file from the archive);
        such files are deleted only if nobody opened them for 180 days (configurable).
  aiclean archive <folder|file>… [--apply]
        Move exactly these items to the archive (your choice, e.g. an abandoned or handed-over project).
        Without --apply it shows the plan. Protected items are not moved.
  aiclean list                         archive batches and what is in them
  aiclean links                        add symbolic links to older archives (safe to repeat)
  aiclean map [--root <folder>|--mac] [--deep]   Disk Map: what takes how much space (read only)
        Remembers past scans: first re-measures caches, folders cleaned before and the largest folders, and
        stops once 80% of the space is re-measured; --deep measures the rest.
  aiclean archive-image --on <disk> [--apply]       move the archive into an APFS disk image on this disk
  aiclean archive-image --remove-old <folder> [--apply]  delete the old archive after verifying it against the image
  aiclean archive-image --machine-name [--apply]  name the image after this Mac ("<Mac name> · <ID> — AICleaner Archive")
        On a shared disk (external SSD, network, cloud) each Mac has its own archive: the name starts with the Mac name,
        and the archive is recognized by the machine ID (a hash of the hardware UUID), so renaming a Mac or equal names do not matter.
  aiclean find <text>                  find a file in the archive by name
  aiclean restore <batch> <numbers…>   restore files to their original place
  aiclean restore <batch> --all        restore the whole batch
  aiclean purge [--apply] [--yes]      delete permanently what has passed its archive retention period

  Git projects (a folder with .git) can be moved to the archive whole, with history and uncommitted changes. A stub
  with README/AGENTS.md/CLAUDE.md stays in place (where the project is, how to restore it); the registry of all such projects is
  ~/Library/Application Support/AICleaner/archived-projects.md. Not moved: projects open right now, with
  login items, or with git worktrees in other folders. A project is never picked automatically, only by your choice.
  aiclean judge <folder|file>… [--provider codex|claude|api] [--json]
        AI decides whether a folder can go: delete (recreated by a command: node_modules, caches, builds),
        archive, review yourself, or keep. Only looks, changes nothing.

  aiclean ask <folder|file> [question…] [--provider codex|claude]
        Ask AI about a folder: what it is, when it was used, what depends on it (open files,
        login items, owning app, git) and what happens if it is moved to the archive. Only looks.

  --root defaults to ~/Downloads. --ai and judge send AI only metadata: name, path from ~,
  type, size, age, and for folders the names of top-level items and extension counts (no contents).
  AI defaults to Codex CLI through the account already signed in at ~/.codex (several: in Settings, tried in turn; no API key).
  --provider claude uses Claude Code CLI (profile ~/.claude); api uses the ANTHROPIC_API_KEY key.
""")

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data(tr("Ошибка: \(msg)\n", "Error: \(msg)\n").utf8))
    exit(1)
}

/// Strict left-to-right parsing: unknown options, missing values and stray words are errors,
/// so a typo can never silently turn into a different (possibly destructive) command.
struct Args {
    var flags: Set<String> = []
    var options: [String: String] = [:]
    var positional: [String] = []

    init(_ raw: [String], flags allowedFlags: Set<String>, options allowedOptions: Set<String>, maxPositional: Int) {
        var i = 0
        while i < raw.count {
            let a = raw[i]
            if a.hasPrefix("--") {
                if allowedFlags.contains(a) { flags.insert(a) }
                else if allowedOptions.contains(a) {
                    guard i + 1 < raw.count, !raw[i + 1].hasPrefix("--"), !raw[i + 1].isEmpty else {
                        fail(tr("после \(a) нужно значение", "\(a) needs a value"))
                    }
                    options[a] = raw[i + 1]
                    i += 1
                } else { fail(tr("неизвестный параметр \(a)", "unknown option \(a)")) }
            } else { positional.append(a) }
            i += 1
        }
        if positional.count > maxPositional { fail(tr("лишние аргументы: \(positional.dropFirst(maxPositional).joined(separator: " "))", "extra arguments: \(positional.dropFirst(maxPositional).joined(separator: " "))")) }
    }
}

var rawArgs = Array(CommandLine.arguments.dropFirst())
func expand(_ p: String) -> URL { URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL }

let dateFmt: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: tr("ru_RU", "en_US"))
    f.dateFormat = "d MMM yyyy"
    return f
}()

/// Test hook, debug builds only: AICLEANER_NOW=2027-06-01 pretends today is that date.
/// Release builds always use the real clock, so the quarantine period cannot be skipped.
let now: Date = {
    #if DEBUG
    guard let s = ProcessInfo.processInfo.environment["AICLEANER_NOW"] else { return Date() }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    guard let d = f.date(from: s) else { fail(tr("AICLEANER_NOW должен быть в виде ГГГГ-ММ-ДД", "AICLEANER_NOW must look like YYYY-MM-DD")) }
    return d
    #else
    if ProcessInfo.processInfo.environment["AICLEANER_NOW"] != nil {
        FileHandle.standardError.write(Data(tr("AICLEANER_NOW игнорируется в рабочей сборке\n", "AICLEANER_NOW is ignored in a release build\n").utf8))
    }
    return Date()
    #endif
}()

func loadConfig() -> Config {
    guard let c = AppFiles.load(Config.self, from: AppFiles.configURL) else {
        fail(tr("сначала укажите папку архива: aiclean setup --quarantine <папка>", "set the archive folder first: aiclean setup --quarantine <folder>"))
    }
    return c
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n - 1)) + "…" : s + String(repeating: " ", count: n - s.count)
}

func assess(root: URL, config: Config, useAI: Bool, requireAI: Bool, provider: AISettings.Provider?) async -> [Assessment] {
    let store = QuarantineStore(config: config)
    do {
        let items = try Scanner().scan(root: root, excluding: [store.root])
        let feedback = AppFiles.load(Feedback.self, from: AppFiles.feedbackURL) ?? Feedback()
        let dups = Scorer.findDuplicates(items)
        var result = Scorer(policy: config.policy, feedback: feedback, now: now).assess(items, duplicateOf: dups)
        if useAI {
            let ai = makeAdvisor(config, provider: provider)
            let (inputs, ids) = AdvisorMerge.inputs(for: result, now: now, profiles: true)
            print(tr("ИИ (\(providerName(config, provider: provider))): отправляю метаданные \(inputs.count) объектов (без содержимого)…", "AI (\(providerName(config, provider: provider))): sending metadata of \(inputs.count) items (no contents)…"))
            do {
                AdvisorMerge.apply(try await ai.advise(inputs), to: &result, ids: ids)
                if let c = ai as? CLIAdvisor, let used = c.lastUsed { print(tr("Ответил: \(used)", "Answered by: \(used)")) }
            } catch {
                // Never apply a plan that differs from what the user asked for.
                if requireAI { fail(tr("ИИ недоступен (\(error)) — ничего не перенесено. Повторите или запустите без --ai.", "AI is unavailable (\(error)), nothing was moved. Try again or run without --ai.")) }
                print(tr("ИИ недоступен (\(error)) — решение только по правилам.", "AI is unavailable (\(error)), deciding by the rules only."))
            }
        }
        return result
    } catch {
        fail("\(error)")
    }
}

func parseProvider(_ s: String?) -> AISettings.Provider? {
    guard let s else { return nil }
    guard let p = AISettings.Provider(rawValue: s) else { fail(tr("--provider: codex, claude или api", "--provider: codex, claude or api")) }
    return p
}

func providerName(_ config: Config, provider: AISettings.Provider?) -> String {
    (provider ?? config.ai.provider).rawValue
}

func makeAdvisor(_ config: Config, provider: AISettings.Provider?) -> Advisor {
    var s = config.ai
    if let provider { s.provider = provider }
    if s.provider == .api {
        guard let ai = ClaudeAdvisor.fromEnvironment() else { fail(tr("для --provider api нужен ANTHROPIC_API_KEY", "--provider api needs ANTHROPIC_API_KEY")) }
        return ai
    }
    return CLIAdvisor(settings: s)
}

let verdictTitles: [String: String] = ["quarantine": tr("убрать", "archive"), "review": tr("посмотреть самому", "review yourself"), "keep": tr("оставить", "keep")]

func printAssessments(_ list: [Assessment], all: Bool) {
    let order: [Verdict] = [.quarantine, .review, .keep, .protected]
    let titles: [Verdict: String] = [
        .quarantine: tr("В архив", "Archive"), .review: tr("Посмотреть самому", "Review yourself"), .keep: tr("Оставить", "Keep"),
        .protected: tr("Защищено (не трогаю)", "Protected (left alone)"),
    ]
    for v in order {
        let group = list.filter { $0.verdict == v }.sorted { $0.item.size > $1.item.size }
        guard !group.isEmpty, all || v == .quarantine || v == .review else { continue }
        let total = group.reduce(Int64(0)) { $0 + $1.item.size }
        print(tr("\n\(titles[v]!) — \(group.count) шт., \(formatBytes(total))", "\n\(titles[v]!) — \(group.count) items, \(formatBytes(total))"))
        for a in group {
            let why = a.aiReason.map { tr("ИИ: \($0)", "AI: \($0)") } ?? a.reasons.joined(separator: "; ")
            print("  \(pad(a.item.displayName, 42)) \(pad(formatBytes(a.item.size), 10)) \(pad(tr("\(a.idleDays) дн.", "\(a.idleDays) d"), 9)) \(why)")
        }
    }
    let hidden = list.filter { $0.verdict == .keep || $0.verdict == .protected }.count
    if !all && hidden > 0 { print(tr("\n(ещё \(hidden) объектов оставлены или защищены — показать: --all)", "\n(\(hidden) more items are kept or protected; show them: --all)")) }
}

let command = rawArgs.isEmpty ? "help" : rawArgs.removeFirst()

switch command {
case "setup":
    let a = Args(rawArgs, flags: [], options: ["--quarantine", "--retention"], maxPositional: 0)
    guard let q = a.options["--quarantine"] else { fail(tr("нужен --quarantine <папка>", "--quarantine <folder> is required")) }
    var retention = 90
    if let r = a.options["--retention"] {
        guard let v = Int(r), v >= 7 else { fail(tr("--retention: целое число дней, не меньше 7", "--retention: a whole number of days, at least 7")) }
        retention = v
    }
    let url = expand(q)
    let plan = Cleaner.plan(for: url, current: AppFiles.load(Config.self, from: AppFiles.configURL))
    if plan.existingPlainBatches > 0 && Cleaner.recommendedStorage(for: url) == .image {
        print(tr("Здесь уже есть архив (\(plan.existingPlainBatches) партий) — оставляю его как есть. Перенести в образ: aiclean archive-image --on \"\(url.path)\" --apply",
             "There is already an archive here (\(plan.existingPlainBatches) batches), leaving it as is. Move it into a disk image: aiclean archive-image --on \"\(url.path)\" --apply"))
    }
    let config: Config
    do { config = try Cleaner.setup(quarantine: url, retentionDays: retention, keeping: AppFiles.load(Config.self, from: AppFiles.configURL)) }
    catch { fail("\(error)") }
    let kind = config.containerImage != nil ? tr("образ APFS (\(config.containerImage!))", "APFS disk image (\(config.containerImage!))")
        : QuarantineStore.isCloud(url) ? tr("облачная папка", "cloud folder") : tr("папка", "folder")
    print(tr("Архив: \(config.containerImage ?? config.quarantineRoot) — \(kind)\nДиск (UUID): \(config.volumeUUID ?? "неизвестно")\nСрок хранения в архиве: \(retention) дн.",
             "Archive: \(config.containerImage ?? config.quarantineRoot) — \(kind)\nDisk (UUID): \(config.volumeUUID ?? "unknown")\nKept in the archive for: \(retention) days"))
    if plan.machineScoped { print(tr("Свой архив этого Mac («\(Cleaner.machineName)», ID \(Cleaner.machineID)): другие компьютеры на этом диске получают свои.",
                                    "This Mac has its own archive (\"\(Cleaner.machineName)\", ID \(Cleaner.machineID)): other computers on this disk get their own.")) }

case "scan", "quarantine":
    let a = Args(rawArgs, flags: command == "scan" ? ["--ai", "--all"] : ["--ai", "--all", "--apply", "--links"],
                 options: ["--root", "--provider"], maxPositional: 0)
    let provider = parseProvider(a.options["--provider"])
    let useAI = a.flags.contains("--ai")
    let apply = a.flags.contains("--apply")
    let all = a.flags.contains("--all")
    let links = a.flags.contains("--links")
    let root = expand(a.options["--root"] ?? "~/Downloads")
    let config = loadConfig()
    let list = await assess(root: root, config: config, useAI: useAI || provider != nil, requireAI: apply, provider: provider)
    print(tr("Папка: \(root.path)", "Folder: \(root.path)"))
    printAssessments(list, all: all)
    guard command == "quarantine" else { break }
    let chosen = list.filter { $0.verdict == .quarantine }
    if chosen.isEmpty { print(tr("\nНечего отправлять в архив.", "\nNothing to move to the archive.")); break }
    let size = chosen.reduce(Int64(0)) { $0 + $1.item.size }
    guard apply else {
        print(tr("\nПРОБНЫЙ ЗАПУСК: ничего не перенесено. Освободится \(formatBytes(size)).", "\nDRY RUN: nothing was moved. This would free up \(formatBytes(size))."))
        print(tr("Чтобы перенести \(chosen.count) объектов в \(config.quarantineRoot): добавьте --apply", "To move \(chosen.count) items to \(config.quarantineRoot): add --apply"))
        break
    }
    let store = QuarantineStore(config: config, log: { print("  " + $0) })
    do {
        print(tr("\nПереношу \(chosen.count) объектов (\(formatBytes(size)))…", "\nMoving \(chosen.count) items (\(formatBytes(size)))…"))
        let (dir, m) = try store.quarantine(chosen, sourceRoot: root, leaveAlias: { _ in links })
        let ok = m.items.filter { $0.status == .quarantined }.count
        let bad = m.items.filter { $0.status == .failed }.count
        print(tr("Готово: партия \(m.batchId), в архиве \(ok), ошибок \(bad).", "Done: batch \(m.batchId), archived \(ok), errors \(bad)."))
        print(tr("Папка партии: \(dir.path)", "Batch folder: \(dir.path)"))
        print(tr("Удаление навсегда не раньше \(dateFmt.string(from: m.purgeAfter)). Вернуть: aiclean restore \(m.batchId)", "Permanent deletion not before \(dateFmt.string(from: m.purgeAfter)). Restore: aiclean restore \(m.batchId)"))
    } catch { fail("\(error)") }

case "archive":
    let a = Args(rawArgs, flags: ["--apply"], options: [], maxPositional: 1000)
    guard !a.positional.isEmpty else { fail(tr("укажите, что перенести: aiclean archive ~/Projects/old-project", "say what to move: aiclean archive ~/Projects/old-project")) }
    let config = loadConfig()
    let result: Cleaner.ScanResult
    do { result = try await Cleaner.judge(paths: a.positional.map(expand), config: config, now: now, advisor: nil) } catch { fail("\(error)") }
    let movable = result.assessments.filter { $0.verdict != .protected }
    for x in result.assessments {
        let kind = x.item.gitProject ? tr("git-проект: \(x.item.gitSummary ?? "")", "git project: \(x.item.gitSummary ?? "")") : x.category.title
        if let why = x.item.protectedReason { print(tr("⛔ \(x.item.path) — не переношу: \(why)", "⛔ \(x.item.path) — not moving: \(why)")) }
        else { print("→ \(x.item.path) — \(formatBytes(x.item.size)), \(kind)") }
    }
    guard !movable.isEmpty else { print(tr("Нечего переносить.", "Nothing to move.")); break }
    guard a.flags.contains("--apply") else {
        let bytes = formatBytes(movable.reduce(0) { $0 + $1.item.size })
        print(tr("\nПРОБНЫЙ ЗАПУСК. Перенести \(movable.count) объект(ов) (\(bytes)) в архив: добавьте --apply", "\nDRY RUN. To move \(movable.count) item(s) (\(bytes)) to the archive: add --apply"))
        if movable.contains(where: { $0.item.gitProject }) {
            print(tr("Git-проекты уедут целиком; на месте останется заглушка с README/AGENTS.md/CLAUDE.md — где проект и как вернуть.",
                     "Git projects move whole; a stub with README/AGENTS.md/CLAUDE.md stays in place, saying where the project is and how to restore it."))
        }
        break
    }
    var store = QuarantineStore(config: config, log: { print("  " + $0) })
    let monitor = TransferMonitor()
    let lastLine = LockedDate()
    monitor.onChange = { t in  // one status line every 2 s, to stderr
        guard lastLine.due(2) else { return }
        var line = lastLine.prefix + tr("… \(min(t.processed + (t.current == nil ? 0 : 1), t.rows.count)) из \(t.rows.count) · \(formatBytes(t.bytesDone)) из \(formatBytes(t.bytesTotal))",
                                     "… \(min(t.processed + (t.current == nil ? 0 : 1), t.rows.count)) of \(t.rows.count) · \(formatBytes(t.bytesDone)) of \(formatBytes(t.bytesTotal))")
        if t.rate > 0 { line += tr(" · \(formatBytes(Int64(t.rate)))/с", " · \(formatBytes(Int64(t.rate)))/s") }
        if let st = t.stage { line += " · \(st.title.lowercased())" }
        if !t.lanes.isEmpty { line += tr(" · потоков \(t.lanes.count)", " · threads \(t.lanes.count)")
            + (t.workerMax > 0 ? tr(" (запись до \(t.workerLimit) из \(t.workerMax))", " (writing up to \(t.workerLimit) of \(t.workerMax))") : "") }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
    store.monitor = monitor
    let groups = Dictionary(grouping: movable, by: { URL(fileURLWithPath: $0.item.path).deletingLastPathComponent() })
    for (n, (parent, group)) in groups.enumerated() {
        // one batch per parent folder: say which one the counters are about
        lastLine.prefix = groups.count > 1 ? "[\(n + 1)/\(groups.count) \(parent.lastPathComponent)] " : ""
        do {
            let (_, m) = try store.quarantine(group, sourceRoot: parent, leaveAlias: { _ in false })
            for e in m.items {
                if e.status == .quarantined { print(tr("✓ \(e.name): партия \(m.batchId) №\(e.id)", "✓ \(e.name): batch \(m.batchId) #\(e.id)")
                    + (e.projectStub != nil ? tr(" — заглушка на месте", ", stub in place") : "")
                    + tr(". Вернуть: aiclean restore \(m.batchId) \(e.id)", ". Restore: aiclean restore \(m.batchId) \(e.id)")) }
                else { print("✗ \(e.name): \(e.note ?? tr("не перенесено", "not moved"))") }
            }
        } catch { fail("\(error)") }
    }
    print(tr("Реестр проектов в архиве: \(ProjectStub.registryURL.path)", "Registry of archived projects: \(ProjectStub.registryURL.path)"))

case "judge":
    let a = Args(rawArgs, flags: ["--json", "--no-ai"], options: ["--provider"], maxPositional: 100)
    guard !a.positional.isEmpty else { fail(tr("укажите папку: aiclean judge ~/Projects/old-app/node_modules", "name a folder: aiclean judge ~/Projects/old-app/node_modules")) }
    let provider = parseProvider(a.options["--provider"])
    let config = loadConfig()
    let advisor: Advisor? = a.flags.contains("--no-ai") ? nil : makeAdvisor(config, provider: provider)
    let paths = a.positional.map(expand)
    if !a.flags.contains("--json") && advisor != nil {
        print(tr("ИИ (\(providerName(config, provider: provider))): смотрю \(paths.count) объект(ов) — только имена и счётчики, без содержимого…",
                 "AI (\(providerName(config, provider: provider))): looking at \(paths.count) item(s), names and counts only, no contents…"))
    }
    let result: Cleaner.ScanResult
    do { result = try await Cleaner.judge(paths: paths, config: config, now: now, advisor: advisor) } catch { fail("\(error)") }
    let used = (advisor as? CLIAdvisor)?.lastUsed
    if a.flags.contains("--json") {
        let rows: [[String: Any]] = result.assessments.map { x in
            var r: [String: Any] = ["path": x.item.path, "size": x.item.size, "files": x.item.fileCount, "idleDays": x.idleDays,
                                    "verdict": x.verdict.rawValue, "reasons": x.reasons]
            if let v = x.aiVerdict { r["aiVerdict"] = v }
            if let v = x.aiReason { r["aiReason"] = v }
            if let v = x.aiRecreate { r["recreate"] = v }
            if let v = x.item.protectedReason { r["protected"] = v }
            return r
        }
        var top: [String: Any] = ["items": rows]
        if let used { top["answeredBy"] = used }
        if let e = result.aiError { top["aiError"] = e }
        let d = try! JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(data: d, encoding: .utf8)!)
        break
    }
    for x in result.assessments {
        print("\n\(x.item.path)")
        print(tr("  \(formatBytes(x.item.size)), файлов: \(x.item.fileCount), не использовался \(x.idleDays) дн.", "  \(formatBytes(x.item.size)), files: \(x.item.fileCount), idle \(x.idleDays) days"))
        if let why = x.item.protectedReason {
            print(tr("  ⛔ НЕ ТРОГАТЬ: \(why)", "  ⛔ DO NOT TOUCH: \(why)"))
            continue
        }
        let ai = x.aiVerdict
        let decision: String
        switch (x.verdict, ai) {
        case (.quarantine, _) where x.aiRecreate != nil: decision = tr("✅ МОЖНО УДАЛИТЬ — воссоздаётся (уходит в архив, вернуть можно)", "✅ CAN DELETE — it is recreated (goes to the archive, can be restored)")
        case (.quarantine, _): decision = tr("✅ МОЖНО В АРХИВ", "✅ CAN ARCHIVE")
        case (_, "quarantine"?) where x.aiRecreate != nil:
            decision = tr("🟡 ИИ: можно удалить (воссоздаётся), но правила пока держат — не использовался \(x.idleDays) из \(x.idleThreshold) дн.",
                          "🟡 AI: can delete (it is recreated), but the rules still hold it — idle \(x.idleDays) of \(x.idleThreshold) days")
        case (_, "quarantine"?): decision = tr("🟡 ИИ: можно в архив, но правила пока держат — не использовался \(x.idleDays) из \(x.idleThreshold) дн.",
                                                    "🟡 AI: can archive, but the rules still hold it — idle \(x.idleDays) of \(x.idleThreshold) days")
        case (.keep, _): decision = tr("🟢 ОСТАВИТЬ", "🟢 KEEP")
        default: decision = tr("🔍 ПОСМОТРЕТЬ САМОМУ", "🔍 REVIEW YOURSELF")
        }
        print("  \(decision)")
        if let r = x.aiReason { print(tr("  ИИ: \(r)", "  AI: \(r)")) }
        else if ai != nil, let rec = x.aiRecreate { print(tr("  Восстановить: \(rec)", "  Recreate: \(rec)")) }
        if !x.reasons.isEmpty { print(tr("  Правила: ", "  Rules: ") + x.reasons.joined(separator: "; ")) }
    }
    if let used { print(tr("\nОтветил: \(used)", "\nAnswered by: \(used)")) }
    if let e = result.aiError { print(tr("\nИИ недоступен — решение только по правилам (\(e))", "\nAI is unavailable, deciding by the rules only (\(e))")) }

case "ask":
    let a = Args(rawArgs, flags: ["--json"], options: ["--provider"], maxPositional: 1000)
    guard let target = a.positional.first else { fail(tr("укажите папку: aiclean ask ~/Library/Caches/com.x что это?", "name a folder: aiclean ask ~/Library/Caches/com.x what is this?")) }
    let question = a.positional.dropFirst().joined(separator: " ")
    let config = AppFiles.load(Config.self, from: AppFiles.configURL)
    var settings = config?.ai ?? AISettings()
    if let p = parseProvider(a.options["--provider"]) { settings.provider = p }
    guard settings.provider != .api else { fail(tr("ask работает через Codex или Claude CLI (--provider codex|claude)", "ask works through Codex or Claude CLI (--provider codex|claude)")) }
    let url = expand(target)
    guard FileManager.default.fileExists(atPath: url.path) else { fail(tr("нет такого пути: \(url.path)", "no such path: \(url.path)")) }
    if !a.flags.contains("--json") { print(tr("Собираю факты о \(url.path) (даты, открытые файлы, автозапуск, git)…", "Gathering facts about \(url.path) (dates, open files, login items, git)…")) }
    guard let ev = FolderEvidence.gather(url, config: config, now: now) else { fail(tr("не удалось прочитать \(url.path)", "could not read \(url.path)")) }
    if !a.flags.contains("--json") { print(tr("Спрашиваю ИИ (\(settings.provider.title))…", "Asking AI (\(settings.provider.title))…")) }
    let adv = CLIAdvisor(settings: settings)
    let x: FolderExplanation
    do { x = try FolderExplain.ask(ev, question: question, advisor: adv) } catch { fail("\(error)") }
    if a.flags.contains("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        struct Out: Encodable { let evidence: FolderEvidence; let answer: FolderExplanation; let answeredBy: String? }
        print(String(data: try! enc.encode(Out(evidence: ev, answer: x, answeredBy: adv.lastUsed)), encoding: .utf8)!)
        break
    }
    let titles = ["delete": tr("✅ можно удалить — воссоздаётся", "✅ can delete — it is recreated"), "archive": tr("📦 можно в архив", "📦 can archive"),
                  "review": tr("🔍 решать вам", "🔍 your call"), "keep": tr("⛔ оставить", "⛔ keep")]
    print(tr("""

    \(url.path) — \(ev.size), файлов: \(ev.fileCount)
    \(question.isEmpty ? "" : "Вопрос: \(question)\n")
    Что это:        \(x.what)
    Когда:          \(x.lastUsed)
    Кто пользуется: \(x.usedBy)
    Если в архив:   \(x.ifArchived)
    Ответ:          \(x.answer)
    Вердикт:        \(titles[x.verdict] ?? x.verdict) (уверенность: \(x.confidence))\(x.recreate.isEmpty ? "" : "\nВосстановить:   \(x.recreate)")
    """, """

    \(url.path) — \(ev.size), files: \(ev.fileCount)
    \(question.isEmpty ? "" : "Question: \(question)\n")
    What it is:     \(x.what)
    When used:      \(x.lastUsed)
    Used by:        \(x.usedBy)
    If archived:    \(x.ifArchived)
    Answer:         \(x.answer)
    Verdict:        \(titles[x.verdict] ?? x.verdict) (confidence: \(x.confidence))\(x.recreate.isEmpty ? "" : "\nRecreate:       \(x.recreate)")
    """))
    let openNow = ev.openNow.isEmpty ? tr("никем", "by nobody") : ev.openNow.joined(separator: ", ")
    let refs = ev.referencedBy.isEmpty ? tr("нет", "none") : ev.referencedBy.joined(separator: ", ")
    let owner = ev.owningApp.map { tr("; владелец — \($0)", "; owner — \($0)") } ?? ""
    let guardNote = ev.protectedReason.map { tr("; защита — \($0)", "; protected — \($0)") } ?? ""
    print(tr("Факты: открыто сейчас — \(openNow); упоминания — \(refs)\(owner)\(guardNote)", "Facts: open right now — \(openNow); mentioned in — \(refs)\(owner)\(guardNote)"))
    if let used = adv.lastUsed { print(tr("Ответил: \(used)", "Answered by: \(used)")) }

case "links":
    _ = Args(rawArgs, flags: [], options: [], maxPositional: 0)
    let store = QuarantineStore(config: loadConfig())
    do {
        let r = try store.upgradeLinks(log: { print($0) })
        print(tr("Обновлено ссылок: \(r.upgraded)", "Links updated: \(r.upgraded)")
              + (r.skipped.isEmpty ? "" : tr("; не тронуто (там уже не наша ссылка): \(r.skipped.count)", "; left alone (no longer our link there): \(r.skipped.count)")))
        r.skipped.prefix(20).forEach { print("  • " + $0) }
    } catch { fail("\(error)") }

case "list":
    _ = Args(rawArgs, flags: [], options: [], maxPositional: 0)
    let store = QuarantineStore(config: loadConfig())
    do {
        let b = try store.batches()
        if b.isEmpty { print(tr("Архив пуст.", "The archive is empty.")) }
        for (_, m) in b {
            let active = m.items.filter { $0.status == .quarantined }
            print(tr("\nПартия \(m.batchId): \(active.count) объектов, \(formatBytes(m.activeSize)), удалится после \(dateFmt.string(from: m.purgeAfter))",
                     "\nBatch \(m.batchId): \(active.count) items, \(formatBytes(m.activeSize)), deleted after \(dateFmt.string(from: m.purgeAfter))"))
            for e in m.items {
                print("  #\(e.id) [\(e.status.rawValue)] \(e.name) — \(formatBytes(e.size)) ← \(e.originalPath)\(e.note.map { " (\($0))" } ?? "")")
            }
        }
    } catch { fail("\(error)") }

case "find":
    let a = Args(rawArgs, flags: [], options: [], maxPositional: 1)
    guard let q = a.positional.first else { fail(tr("что искать?", "what to look for?")) }
    do {
        let hits = try QuarantineStore(config: loadConfig()).search(q)
        if hits.isEmpty { print(tr("В архиве не найдено: \(q)", "Not found in the archive: \(q)")) }
        for (b, e) in hits { print(tr("\(b) #\(e.id): \(e.name) ← \(e.originalPath)\n  вернуть: aiclean restore \(b) \(e.id)", "\(b) #\(e.id): \(e.name) ← \(e.originalPath)\n  restore: aiclean restore \(b) \(e.id)")) }
    } catch { fail("\(error)") }

case "restore":
    let a = Args(rawArgs, flags: ["--all"], options: [], maxPositional: 10_000)
    guard let batch = a.positional.first else { fail(tr("укажите партию (aiclean list)", "name a batch (aiclean list)")) }
    let rest = Array(a.positional.dropFirst())
    let ids = rest.map { s -> Int in
        guard let n = Int(s), n > 0 else { fail(tr("«\(s)» — не номер файла (номера смотрите в aiclean list)", "\"\(s)\" is not a file number (see the numbers in aiclean list)")) }
        return n
    }
    if ids.isEmpty && !a.flags.contains("--all") { fail(tr("укажите номера файлов или --all для всей партии", "give file numbers, or --all for the whole batch")) }
    if !ids.isEmpty && a.flags.contains("--all") { fail(tr("либо номера, либо --all", "either numbers or --all, not both")) }
    let store = QuarantineStore(config: loadConfig(), log: { print("  " + $0) })
    var feedback = AppFiles.load(Feedback.self, from: AppFiles.feedbackURL) ?? Feedback()
    do {
        let done = try store.restore(batchId: batch, itemIds: ids.isEmpty ? nil : ids, feedback: &feedback)
        try AppFiles.save(feedback, to: AppFiles.feedbackURL)
        print(tr("Возвращено: \(done.count). Похожие файлы теперь будут предлагаться реже.", "Restored: \(done.count). Similar files will be suggested less often now."))
    } catch { fail("\(error)") }

case "purge":
    let a = Args(rawArgs, flags: ["--apply", "--yes"], options: [], maxPositional: 0)
    let apply = a.flags.contains("--apply")
    let store = QuarantineStore(config: loadConfig(), log: { print("  " + $0) })
    do {
        // The list shown and confirmed is exactly the list deleted.
        let due = try store.duePurge(now: now)
        if due.isEmpty { print(tr("Срок хранения в архиве ещё ни у чего не истёк.", "Nothing in the archive has passed its retention period yet.")); break }
        let size = due.reduce(Int64(0)) { $0 + $1.item.size }
        print(tr("Срок истёк у \(due.count) объектов (\(formatBytes(size))):", "Retention period passed for \(due.count) items (\(formatBytes(size))):"))
        for (b, e) in due { print("  \(b) #\(e.id): \(e.name)") }
        guard apply else { print(tr("\nПРОБНЫЙ ЗАПУСК. Удалить навсегда: aiclean purge --apply", "\nDRY RUN. Delete permanently: aiclean purge --apply")); break }
        if !a.flags.contains("--yes") {
            print(tr("\nЭто удалит файлы НАВСЕГДА (без корзины). Введите «да» для подтверждения: ", "\nThis deletes the files PERMANENTLY (no Trash). Type \"yes\" to confirm: "), terminator: "")
            guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == tr("да", "yes") else { print(tr("Отменено.", "Cancelled.")); break }
        }
        let gone = try store.purge(due, now: now)
        print(tr("Удалено навсегда: \(gone.count).", "Deleted permanently: \(gone.count)."))
    } catch { fail("\(error)") }

case "map":
    let a = Args(rawArgs, flags: ["--mac", "--deep"], options: ["--root", "--depth"], maxPositional: 0)
    if let d = a.options["--depth"].flatMap(Int.init) { DiskMap.parallelDepth = d }
    let root = a.flags.contains("--mac") ? DiskMap.wholeMacRoot : expand(a.options["--root"] ?? "~")
    let started = Date()
    let scan = SmartMapScan(root: root, priorityPaths: SmartMapScan.priorityPaths(archive: AppFiles.load(Config.self, from: AppFiles.configURL)))
    var firstUseful: TimeInterval?
    var lastPhase: SmartMapScan.Phase?
    scan.onUpdate = { tree, st in
        if firstUseful == nil && !tree.children.isEmpty { firstUseful = Date().timeIntervalSince(started) }
        if st.phase != lastPhase {
            if lastPhase == .priority {
                print(String(format: tr("  крупное пересчитано: %d папок, %.0f%% объёма за %.1f с", "  large folders re-measured: %d folders, %.0f%% of the space in %.1f s"), st.unitsDone,
                             (st.coverage ?? 0) * 100, Date().timeIntervalSince(started)))
            }
            lastPhase = st.phase
        }
    }
    if scan.hasMemory { print(tr("По памяти от \(dateFmt.string(from: scan.status.rememberedFrom ?? Date())): карта показана сразу; пересчитываю крупное…",
                                  "From memory of \(dateFmt.string(from: scan.status.rememberedFrom ?? Date())): the map is shown at once; re-measuring the large folders…")) }
    let (tree, st) = scan.run(deep: a.flags.contains("--deep"))
    let secs = String(format: "%.1f", Date().timeIntervalSince(started))
    let firstSecs = String(format: "%.1f", firstUseful ?? 0)
    print(tr("\(tree.name): \(formatBytes(tree.size)), \(secs) с; карта доступна через \(firstSecs) с", "\(tree.name): \(formatBytes(tree.size)), \(secs) s; map ready after \(firstSecs) s"))
    if let c = st.coverage { print(tr("Пересчитано в этот раз: \(Int(c * 100))% объёма", "Re-measured this time: \(Int(c * 100))% of the space") + (st.complete ? tr(" (всё)", " (all)") : "")) }
    if st.stoppedAtCoverage { print(tr("Остановился на \(Int(scan.coverageTarget * 100))%: остальное — по прошлому скану. Досчитать всё: aiclean map --deep",
                                       "Stopped at \(Int(scan.coverageTarget * 100))%: the rest is from the previous scan. Measure the rest: aiclean map --deep")) }
    for c in tree.children.prefix(15) { print("  \(pad(c.name, 40)) \(pad(formatBytes(c.size), 11))\(c.estimated ? tr(" ~ по памяти", " ~ from memory") : "")") }
    if tree.otherSize > 0 { print("  \(pad(tr("прочее (\(tree.otherCount))", "other (\(tree.otherCount))"), 40)) \(formatBytes(tree.otherSize))") }

case "archive-image":
    // Move the archive into an APFS sparse-bundle image (compact on exFAT disks), keeping old copies.
    let a = Args(rawArgs, flags: ["--apply", "--machine-name"], options: ["--on", "--size", "--remove-old"], maxPositional: 0)
    let config = loadConfig()
    let old = QuarantineStore(config: config, log: { print("  " + $0) })
    if a.flags.contains("--machine-name") {
        do {
            let r = try Cleaner.machineRenamePlan(config)
            print(tr("Образ архива: \(r.from.path)\nНовое имя:    \(r.to.lastPathComponent)", "Archive disk image: \(r.from.path)\nNew name:           \(r.to.lastPathComponent)"))
            print(tr("Том внутри, его точка монтирования и все ссылки на файлы не меняются; другие компьютеры на этом диске заводят свои архивы.",
                     "The volume inside, its mount point and all links to files stay the same; other computers on this disk set up their own archives."))
            guard a.flags.contains("--apply") else { print(tr("ПРОБНЫЙ ЗАПУСК. Переименовать (образ будет на миг отключён): добавьте --apply", "DRY RUN. To rename (the image is detached for a moment): add --apply")); break }
            let n = try Cleaner.renameImageForMachine(config)
            print(tr("Готово: \(n.containerImage!)", "Done: \(n.containerImage!)"))
        } catch { fail("\(error)") }
        break
    }
    if let oldRootPath = a.options["--remove-old"] {
        guard config.containerImage != nil else { fail(tr("архив ещё не в образе — удалять старые копии нельзя", "the archive is not in a disk image yet, so old copies cannot be deleted")) }
        let oldRoot = expand(oldRootPath)
        guard oldRoot.path != old.root.path else { fail(tr("это и есть текущий архив", "this is the current archive")) }
        do {
            let (n, bytes) = try ArchiveMigration.removeOld(oldRoot: oldRoot, newStore: old, apply: a.flags.contains("--apply"),
                                                            log: { print("  " + $0) })
            if a.flags.contains("--apply"), var c = Cleaner.loadConfig(),
               c.previousArchiveRoot.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) == oldRoot.standardizedFileURL.path {
                c.previousArchiveRoot = nil
                try AppFiles.save(c, to: AppFiles.configURL)
            }
            print(a.flags.contains("--apply")
                  ? tr("Старый архив удалён: \(n) объектов сверены с образом, освобождено место под \(formatBytes(bytes)) данных.",
                       "Old archive deleted: \(n) items verified against the image, freed up space for \(formatBytes(bytes)) of data.")
                  : tr("ПРОБНЫЙ ЗАПУСК: все \(n) объектов (\(formatBytes(bytes))) есть в образе и совпадают. Удалить старые копии: добавьте --apply",
                       "DRY RUN: all \(n) items (\(formatBytes(bytes))) are in the image and match. To delete the old copies: add --apply"))
        } catch { fail("\(error)") }
        break
    }
    guard let on = a.options["--on"] else { fail(tr("укажите папку или диск для образа: --on <путь>", "name a folder or disk for the image: --on <path>")) }
    guard config.containerImage == nil else { fail(tr("архив уже в образе: \(config.containerImage!)", "the archive is already in a disk image: \(config.containerImage!)")) }
    let image = expand(on).appendingPathComponent(Cleaner.imageFileName())
    do {
        let batches = try old.batches()
        let items = batches.flatMap { $0.manifest.items.filter { $0.status == .quarantined } }
        let dataSize = formatBytes(items.reduce(0) { $0 + $1.size })
        print(tr("Сейчас архив: \(old.root.path) — \(batches.count) партий, \(items.count) объектов, \(dataSize) данных",
                 "Current archive: \(old.root.path) — \(batches.count) batches, \(items.count) items, \(dataSize) of data"))
        print(tr("Новый образ: \(image.path) (APFS, растёт по мере заполнения)", "New disk image: \(image.path) (APFS, grows as it fills)"))
        guard a.flags.contains("--apply") else {
            print(tr("ПРОБНЫЙ ЗАПУСК. Создать образ и перенести (старые копии останутся до отдельной команды): добавьте --apply", "DRY RUN. To create the image and move the archive (old copies stay until a separate command): add --apply"))
            break
        }
        if !FileManager.default.fileExists(atPath: image.path) {
            try ArchiveImage.create(at: image, maxSize: a.options["--size"], volumeName: Cleaner.machineArchiveName())
            print(tr("Образ создан.", "Disk image created."))
        }
        let mp = try ArchiveImage.attach(image)
        var newConfig = config
        newConfig.quarantineRoot = mp.appendingPathComponent("Archive").path
        newConfig.containerImage = image.path
        newConfig.containerSubpath = "Archive"
        newConfig.volumeUUID = QuarantineStore.volumeUUID(of: mp)
        let new = QuarantineStore(config: newConfig, log: { print("  " + $0) })
        let started = Date()
        let r = try ArchiveMigration.migrate(from: old, to: new, newConfig: newConfig, log: { _ in })
        let took = Int(Date().timeIntervalSince(started))
        print(tr("Перенесено и сверено: \(r.items) объектов (\(formatBytes(r.bytes))) за \(took) с; скопировано \(r.copied), уже было \(r.alreadyThere)",
                 "Moved and verified: \(r.items) items (\(formatBytes(r.bytes))) in \(took) s; copied \(r.copied), already there \(r.alreadyThere)"))
        print(tr("Ссылок перенаправлено: \(r.linksRepointed)", "Links repointed: \(r.linksRepointed)")
              + (r.linksSkipped.isEmpty ? "" : tr(", не тронуто (изменены вами): \(r.linksSkipped.count)", ", left alone (changed by you): \(r.linksSkipped.count)")))
        if r.problems.isEmpty {
            print(tr("Готово. Приложение теперь работает с образом. Старый архив не тронут: \(old.root.path)", "Done. The app now works with the disk image. The old archive is untouched: \(old.root.path)"))
            print(tr("Когда убедитесь, что всё открывается: aiclean archive-image --remove-old \"\(old.root.path)\" --apply", "Once you are sure everything opens: aiclean archive-image --remove-old \"\(old.root.path)\" --apply"))
        } else {
            print(tr("ПЕРЕКЛЮЧЕНИЯ НЕ БЫЛО — есть проблемы, старый архив остаётся рабочим:", "NOT SWITCHED — there are problems, the old archive stays in use:"))
            r.problems.forEach { print("  • " + $0) }
            exit(1)
        }
    } catch { fail("\(error)") }

case "help", "--help", "-h":
    print(usage)

default:
    print(usage)
    fail(tr("неизвестная команда «\(command)»", "unknown command \"\(command)\""))
}

final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private var _prefix = ""
    var prefix: String {
        get { lock.withLock { _prefix } }
        set { lock.withLock { _prefix = newValue } }
    }
    func due(_ every: TimeInterval) -> Bool {
        lock.withLock {
            guard Date().timeIntervalSince(last) >= every else { return false }
            last = Date()
            return true
        }
    }
}
