import AICleanerCore
import AppKit
import SwiftUI

struct CleanView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirm = false
    @State private var confirmFreeUp = false
    @State private var expanded: Set<Verdict> = [.quarantine, .review]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.config == nil {
                Empty(icon: "externaldrive.badge.plus", title: tr("Сначала выберите, где хранить архив", "First choose where to keep the archive"),
                      text: tr("Ничего не удаляется сразу: ненужное переносится в папку с датой, лучше на внешний диск.", "Nothing is deleted right away: what you do not need moves to a dated folder, ideally on an external disk.")) {
                    Button(tr("Выбрать папку архива…", "Choose archive folder…")) { model.chooseQuarantineFolder(retention: 90) }
                        .buttonStyle(.borderedProminent)
                }
            } else if model.assessments.isEmpty {
                Empty(icon: "sparkles", title: model.lastScan == nil ? tr("Готов к сканированию", "Ready to scan") : tr("Здесь чисто", "All clean here"),
                      text: model.lastScan == nil
                          ? tr("Сканирование только смотрит и ничего не меняет. Переносите вы сами — кнопкой внизу.", "A scan only looks and changes nothing. You move things yourself with the button below.")
                          : tr("Нечего предложить в этой папке.", "Nothing to suggest in this folder.")) {
                    Button(tr("Сканировать", "Scan")) { Task { await model.scan() } }.buttonStyle(.borderedProminent)
                }
            } else {
                results
                Divider()
                footer
            }
        }
        .navigationTitle(tr("Очистка", "Cleanup"))
        .confirmationDialog(tr("Освободить место на Mac: \(model.selectedFreeUp.count) облачных объектов (\(formatBytes(model.selectedFreeUp.reduce(0) { $0 + $1.item.localSize })))?", "Free up space on this Mac: \(model.selectedFreeUp.count) cloud \(model.selectedFreeUp.count == 1 ? "item" : "items") (\(formatBytes(model.selectedFreeUp.reduce(0) { $0 + $1.item.localSize })))?"),
                            isPresented: $confirmFreeUp, titleVisibility: .visible) {
            Button(tr("Освободить место", "Free up space")) { Task { await model.freeUpSelected() } }
            Button(tr("Отмена", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Из облака ничего не удаляется: на Mac убираются только скачанные копии, при открытии файл скачается снова.", "Nothing is deleted from the cloud: only the downloaded copies are removed from this Mac, and a file downloads again when you open it."))
        }
        .confirmationDialog(tr("Перенести в архив \(model.selectedAssessments.count) объектов (\(formatBytes(model.selectedSize)))?", "Move \(model.selectedAssessments.count) \(model.selectedAssessments.count == 1 ? "item" : "items") to the archive (\(formatBytes(model.selectedSize)))?"),
                            isPresented: $confirm, titleVisibility: .visible) {
            Button(tr("Перенести в архив", "Move to archive")) { Task { await model.quarantineSelected() } }
            Button(tr("Отмена", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Они переедут в \(model.config?.quarantineRoot ?? "")\nВернуть можно в любой момент в разделе «Архив». Навсегда удалится только через \(model.config?.retentionDays ?? 90) дней и только по вашей команде.", "They will move to \(model.config?.quarantineRoot ?? "")\nYou can restore them at any time in the Archive section. They are deleted permanently only after \(model.config?.retentionDays ?? 90) days, and only when you say so.")
                 + (projectCount > 0 ? tr("\n\nGit-проектов: \(projectCount). Каждый уедет целиком — с историей, ветками и незакоммиченными изменениями. На его месте останется папка с README, AGENTS.md и CLAUDE.md: где проект и как вернуть его одной командой (агенты прочтут это первым делом). Проект, открытый сейчас в какой-нибудь программе или запускаемый автоматически, останется на месте.", "\n\nGit projects: \(projectCount). Each one moves whole — with its history, branches and uncommitted changes. In its place stays a stub folder with README, AGENTS.md and CLAUDE.md: where the project is and how to restore it with one command (agents read this first). A project that is open in some app right now or starts automatically stays where it is.") : "")
                 + (linkCount > 0 ? tr("\n\nДля \(linkCount) сомнительных на старом месте останется ссылка: её найдёт поиск, двойной щелчок откроет файл прямо из архива. Такие файлы удаляются, только если к ним не обращались \(model.config?.offloadIdleDays ?? 180) дней.", "\n\nFor \(linkCount) uncertain \(linkCount == 1 ? "item" : "items") a link stays in the old place: search finds it, and a double click opens the file straight from the archive. Such files are deleted only if nobody opened them for \(model.config?.offloadIdleDays ?? 180) days.") : ""))
        }
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.root.lastPathComponent).font(.headline)
                Text(model.root.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Menu(tr("Папка", "Folder")) {
                Button(tr("Загрузки", "Downloads")) { model.setRoot(Cleaner.defaultRoot) }
                let clouds = Cleaner.cloudFolders()
                if !clouds.isEmpty {
                    Divider()
                    ForEach(clouds, id: \.url) { c in Button("☁︎ \(c.name)") { model.setRoot(c.url) } }
                }
                let missing = Cleaner.missingCloudProviders()
                if !missing.isEmpty {
                    Divider()
                    ForEach(missing, id: \.name) { m in
                        Button(tr("\(m.name) — подключить…", "\(m.name) — connect…")) { model.explainMissingCloud(m.name, install: m.install) }
                    }
                }
                Divider()
                Button(tr("Другая папка…", "Other folder…")) { model.chooseRoot() }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .controlSize(.small)
            Spacer()
            Toggle(isOn: $model.useAI) {
                Label(tr("Советы ИИ", "AI advice"), systemImage: "wand.and.stars")
            }
            .toggleStyle(.switch)
            .help(tr("ИИ (по умолчанию Codex CLI через ваши аккаунты) получает имя, путь от ~, тип, размер, возраст и состав папок — без содержимого файлов", "The AI (Codex CLI with your accounts by default) gets the name, path from ~, type, size, age and folder contents — never the contents of files"))
            Button {
                Task { await model.scan() }
            } label: {
                Label(tr("Сканировать", "Scan"), systemImage: "magnifyingglass")
            }
            .keyboardShortcut("r")
            .buttonStyle(.borderedProminent)
            .disabled(model.config == nil)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .overlay(alignment: .bottomLeading) {
            if let note = model.aiNote {
                Text(note).font(.caption).foregroundStyle(.orange).padding(.horizontal, 18).padding(.bottom, 2)
            }
        }
    }

    var results: some View {
        List {
            SummaryStrip()
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 6, trailing: 12))
            ForEach(Verdict.allCases, id: \.self) { v in
                let rows = model.assessments(v)
                if !rows.isEmpty {
                    SwiftUI.Section {
                        if expanded.contains(v) {
                            ForEach(rows, id: \.item.path) { a in ItemRow(a: a) }
                        }
                    } header: {
                        GroupHeader(verdict: v, rows: rows, expanded: Binding(
                            get: { expanded.contains(v) },
                            set: { if $0 { expanded.insert(v) } else { expanded.remove(v) } }))
                    }
                }
            }
        }
        .listStyle(.inset)
        .glassList()
    }

    var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Выбрано: \(model.selectedAssessments.count) · \(formatBytes(model.selectedSize))", "Selected: \(model.selectedAssessments.count) · \(formatBytes(model.selectedSize))")).font(.headline)
                Text(tr("Сначала копия и проверка, потом удаление оригинала", "Copy and verify first, then remove the original")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $model.leaveLinks) {
                Label(tr("Для сомнительных оставлять ссылку", "Leave a link for uncertain items"), systemImage: "link")
            }
            .toggleStyle(.checkbox)
            .help(tr("Отмеченное из «Посмотреть самому» и «Оставить» уедет в архив, а на старом месте останется ссылка: поиск её найдёт, двойной щелчок откроет файл с диска архива.", "Items checked in Review yourself and Keep move to the archive, and a link stays in the old place: search finds it, and a double click opens the file from the archive disk."))
            if !model.selectedFreeUp.isEmpty {
                Button {
                    confirmFreeUp = true
                } label: {
                    Label(tr("Освободить место на Mac", "Free up space on this Mac"), systemImage: "icloud.and.arrow.up")
                }
                .help(tr("Убрать локальные копии выбранных облачных файлов — в облаке они останутся и скачаются при открытии", "Remove the local copies of the selected cloud files — they stay in the cloud and download again when opened"))
            }
            Button(tr("Снять выбор", "Deselect")) { model.selected = [] }.disabled(model.selected.isEmpty)
            Button {
                confirm = true
            } label: {
                Label(tr("Переместить в архив", "Move to archive"), systemImage: "archivebox")
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.large)
            .disabled(model.selectedAssessments.isEmpty || !isDiskReady)
            .help(isDiskReady ? "" : tr("Диск архива не подключён", "The archive disk is not connected"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    var projectCount: Int { model.selectedAssessments.filter { $0.item.gitProject }.count }

    var linkCount: Int {
        model.leaveLinks ? model.selectedAssessments.filter { $0.verdict != .quarantine }.count : 0
    }

    var isDiskReady: Bool { if case .ready = model.disk { return true } else { return false } }
}

struct SummaryStrip: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 10) {
            ForEach(Verdict.allCases, id: \.self) { v in
                let rows = model.assessments(v)
                VStack(alignment: .leading, spacing: 4) {
                    Label(v.title, systemImage: v.icon).font(.caption.weight(.semibold)).foregroundStyle(v.color)
                    Text(formatBytes(rows.reduce(0) { $0 + $1.item.size })).font(.title3.weight(.semibold).monospacedDigit())
                    Text(tr("\(rows.count) объектов", "\(rows.count) \(rows.count == 1 ? "item" : "items")")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(v.color.opacity(0.08)))
            }
        }
    }
}

struct GroupHeader: View {
    @EnvironmentObject var model: AppModel
    let verdict: Verdict
    let rows: [Assessment]
    @Binding var expanded: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button { expanded.toggle() } label: {
                Image(systemName: "chevron.right").rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .buttonStyle(.plain)
            Image(systemName: verdict.icon).foregroundStyle(verdict.color)
            Text(verdict.title).font(.headline)
            Text("\(rows.count) · \(formatBytes(rows.reduce(0) { $0 + $1.item.size }))").foregroundStyle(.secondary)
            Text("— \(verdict.subtitle)").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            Spacer()
            if verdict != .protected {
                let all = rows.allSatisfy { model.selected.contains($0.item.path) }
                Button(all ? tr("Снять все", "Deselect all") : tr("Выбрать все", "Select all")) { model.setAll(verdict, !all) }
                    .buttonStyle(.link).font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

struct ItemRow: View {
    @EnvironmentObject var model: AppModel
    let a: Assessment

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { model.selected.contains(a.item.path) }, set: { _ in model.toggle(a) }))
                .labelsHidden()
                .disabled(a.verdict == .protected)
            Image(nsImage: NSWorkspace.shared.icon(forFile: a.item.path))
                .resizable().frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(a.item.displayName).lineLimit(1).truncationMode(.middle)
                if let ai = a.aiReason {
                    Label(ai, systemImage: "wand.and.stars").font(.caption).foregroundStyle(.purple).lineLimit(2)
                }
                Text(a.reasons.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 3) {
                Text(formatBytes(a.item.size)).monospacedDigit()
                Text(a.idleDays == 0 ? tr("сегодня", "today") : tr("\(a.idleDays) дн. без дела", "idle \(a.idleDays) \(a.idleDays == 1 ? "day" : "days")")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(tr("Спросить ИИ: что это и что будет, если в архив?", "Ask AI: what is this, and what happens if it goes to the archive?")) { model.askTarget = AskTarget(path: a.item.path) }
            Button(tr("Показать в Finder", "Show in Finder")) { revealInFinder(a.item.path) }
            Button(tr("Открыть", "Open")) { NSWorkspace.shared.open(URL(fileURLWithPath: a.item.path)) }
        }
        .opacity(a.verdict == .protected ? 0.7 : 1)
    }
}

struct Empty<Actions: View>: View {
    let icon: String
    let title: String
    let text: String
    @ViewBuilder let actions: Actions
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 46, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.title2.weight(.semibold))
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 440)
            actions.padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
