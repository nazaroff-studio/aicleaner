import AICleanerCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var retention = 90
    @State private var confirmRemoveOld = false
    @State private var offloadIdle = 180
    @State private var policy = Policy()
    @State private var key = ""
    @State private var loaded = false
    @State private var ai = AISettings()
    @State private var codexHomes = ""
    @State private var claudeDirs = ""

    static func list(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            SwiftUI.Section(tr("Где хранить архив", "Where to keep the archive")) {
                LabeledContent(tr("Папка", "Folder")) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(model.config?.quarantineRoot ?? tr("не выбрана", "not chosen")).lineLimit(1).truncationMode(.middle)
                        if let image = model.config?.containerImage {
                            Text(tr("внутри образа APFS: \(image)", "inside APFS disk image: \(image)")).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        if let uuid = model.config?.volumeUUID {
                            Text(tr("Диск запомнен (UUID \(uuid.prefix(8))…) — на другой писать не буду", "Disk remembered (UUID \(uuid.prefix(8))…) — I will not write to another one"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Menu {
                        ForEach(Cleaner.cloudFolders(), id: \.url) { c in
                            Button("☁︎ \(c.name)") { model.chooseCloudArchive(c.url, name: c.name, retention: retention) }
                        }
                        let missing = Cleaner.missingCloudProviders()
                        if !missing.isEmpty {
                            Divider()
                            ForEach(missing, id: \.name) { m in
                                Button(tr("\(m.name) — подключить…", "\(m.name) — connect…")) { model.explainMissingCloud(m.name, install: m.install) }
                            }
                        }
                    } label: {
                        Label(tr("В облако", "To the cloud"), systemImage: "icloud")
                    }
                    .fixedSize()
                    Button(model.config == nil ? tr("Выбрать папку…", "Choose folder…") : tr("Сменить папку…", "Change folder…")) {
                        model.chooseQuarantineFolder(retention: retention)
                    }
                }
                if model.canMoveArchiveIntoImage {
                    HStack {
                        Text(tr("Диск в формате exFAT/FAT/NTFS: мелкие файлы занимают здесь много места. Образ APFS хранит их компактно.", "This disk is exFAT/FAT/NTFS: small files take a lot of space here. An APFS disk image stores them compactly."))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(tr("Перенести архив в образ", "Move archive into disk image")) { Task { await model.moveArchiveIntoImage() } }
                    }
                }
                if let prev = model.config?.previousArchiveRoot {
                    HStack {
                        Text(tr("Старый архив до переноса в образ: \(prev)", "Old archive from before the move into the disk image: \(prev)")).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle)
                        Spacer()
                        Button(tr("Сверить и удалить старые копии", "Verify and delete old copies")) { confirmRemoveOld = true }
                    }
                }
                Stepper(value: $retention, in: 7...730, step: 1) {
                    LabeledContent(tr("Срок хранения в архиве", "Keep in archive for"), value: tr("\(retention) дн.", "\(retention) days"))
                }
                Text(tr("Пока срок не истёк, файлы лежат в архиве и возвращаются одним нажатием. Удаление навсегда — только по вашей команде.", "Until then, files stay in the archive and can be restored with one click. They are deleted permanently only when you say so."))
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $offloadIdle, in: 30...1095, step: 30) {
                    LabeledContent(tr("Файлы со ссылкой — без обращений", "Files with a link — unused for"), value: tr("\(offloadIdle) дн.", "\(offloadIdle) days"))
                }
                Text(tr("Если на старом месте оставлена ссылка, файл удаляется, только когда к нему не обращались столько дней. Каждое открытие через ссылку продлевает срок.", "If a link was left in the old place, the file is deleted only after it has not been used for this many days. Each time you open it through the link, the term starts again."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section(tr("Через сколько дней без использования предлагать", "Suggest after this many days unused")) {
                Stepper(value: $policy.installerIdleDays, in: 7...365) { LabeledContent(tr("Установщики (.dmg, .pkg)", "Installers (.dmg, .pkg)"), value: tr("\(policy.installerIdleDays) дн.", "\(policy.installerIdleDays) days")) }
                Stepper(value: $policy.partialIdleDays, in: 1...90) { LabeledContent(tr("Недокачанные файлы", "Incomplete downloads"), value: tr("\(policy.partialIdleDays) дн.", "\(policy.partialIdleDays) days")) }
                Stepper(value: $policy.duplicateIdleDays, in: 1...365) { LabeledContent(tr("Дубликаты", "Duplicates"), value: tr("\(policy.duplicateIdleDays) дн.", "\(policy.duplicateIdleDays) days")) }
                Stepper(value: $policy.screenshotIdleDays, in: 7...365) { LabeledContent(tr("Скриншоты", "Screenshots"), value: tr("\(policy.screenshotIdleDays) дн.", "\(policy.screenshotIdleDays) days")) }
                Stepper(value: $policy.archiveIdleDays, in: 7...365) { LabeledContent(tr("Сжатые архивы (.zip, .7z…)", "Compressed archives (.zip, .7z…)"), value: tr("\(policy.archiveIdleDays) дн.", "\(policy.archiveIdleDays) days")) }
                Stepper(value: $policy.minIdleDays, in: 14...730) { LabeledContent(tr("Остальное", "Everything else"), value: tr("\(policy.minIdleDays) дн.", "\(policy.minIdleDays) days")) }
                Stepper(value: $policy.documentIdleDays, in: 30...1095) { LabeledContent(tr("Документы", "Documents"), value: tr("\(policy.documentIdleDays) дн.", "\(policy.documentIdleDays) days")) }
                Toggle(tr("Правила сами отмечают только очевидный мусор", "Rules mark only obvious junk on their own"), isOn: $policy.rulesMoveOnlyObviousJunk)
                Text(tr("Личные папки, документы и фото без этой галочки тоже будут отмечаться автоматически. Рекомендуется оставить включённой.", "Without this option, personal folders, documents and photos are marked automatically too. Best left on."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section(tr("Советы ИИ", "AI advice")) {
                Picker(tr("Кто советует", "Who gives advice"), selection: $ai.provider) {
                    ForEach(AISettings.Provider.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                switch ai.provider {
                case .codex:
                    TextField(tr("Аккаунты (CODEX_HOME, по порядку)", "Accounts (CODEX_HOME, in order)"), text: $codexHomes, prompt: Text("~/.codex, ~/.codex-work"))
                    Text(tr("Уже вошедшие аккаунты Codex CLI, без ключа API. Если первый не ответил (лимит, вход истёк) — спрашивается следующий.", "Codex CLI accounts you are already signed in to, no API key needed. If the first one does not answer (limit reached, sign-in expired), the next one is asked."))
                        .font(.caption).foregroundStyle(.secondary)
                case .claude:
                    TextField(tr("Профили (CLAUDE_CONFIG_DIR, по порядку)", "Profiles (CLAUDE_CONFIG_DIR, in order)"), text: $claudeDirs, prompt: Text("~/.claude, ~/.claude-work"))
                    Text(tr("Подписка Claude через Claude Code CLI. Если вход истёк — выполните в Терминале «claude», затем /login.", "Claude subscription through the Claude Code CLI. If the sign-in expired, run \"claude\" in Terminal, then /login."))
                        .font(.caption).foregroundStyle(.secondary)
                case .api:
                    SecureField(tr("Ключ Anthropic API", "Anthropic API key"), text: $key, prompt: Text(model.hasAPIKey ? tr("сохранён в Связке ключей", "saved in Keychain") : "sk-ant-…"))
                    HStack {
                        Text(model.hasAPIKey ? tr("Ключ сохранён в Связке ключей", "Key saved in Keychain") : tr("Ключ не задан", "No key set"))
                            .font(.caption).foregroundStyle(model.hasAPIKey ? .green : .secondary)
                        Spacer()
                        if model.hasAPIKey { Button(tr("Удалить ключ", "Delete key")) { model.saveKey(""); key = "" } }
                        Button(tr("Сохранить ключ", "Save key")) { model.saveKey(key); key = "" }.disabled(key.isEmpty)
                    }
                }
                TextField(tr("Модель (пусто — по умолчанию)", "Model (empty — default)"), text: $ai.model)
                HStack {
                    Spacer()
                    Button(tr("Сохранить выбор ИИ", "Save AI choice")) {
                        ai.codexHomes = Self.list(codexHomes)
                        ai.claudeConfigDirs = Self.list(claudeDirs)
                        model.saveAI(ai)
                    }.disabled(model.config == nil)
                }
                Text(tr("ИИ получает имя, путь от домашней папки (~), тип, размер, сколько дней не открывали, а для папок — имена верхних элементов, частоты расширений и файлы проекта рядом. Содержимое файлов не отправляется. ИИ может сделать решение осторожнее, но не может тронуть защищённое, часто используемое или оставляемую копию дубликата.", "The AI gets the name, the path from your home folder (~), type, size and how many days since it was opened; for folders also the names of top items, extension counts and project files nearby. File contents are not sent. The AI can make a decision more cautious, but cannot touch anything protected, often used, or the copy of a duplicate that is kept."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(tr("Сохранить настройки", "Save settings")) { model.savePolicy(policy, retention: retention, offloadIdleDays: offloadIdle) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.config == nil)
            }
        }
        .formStyle(.grouped)
        .alert(tr("Удалить старый архив?", "Delete the old archive?"), isPresented: $confirmRemoveOld) {
            Button(tr("Сверить и удалить", "Verify and delete"), role: .destructive) { Task { await model.removePreviousArchive() } }
            Button(tr("Отмена", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Сначала каждый файл будет заново сверен с образом. Если хоть один не совпадёт — ничего не удаляется.", "First every file is verified again against the disk image. If even one does not match, nothing is deleted."))
        }
        .glassList()
        .onAppear {
            guard !loaded else { return }
            loaded = true
            retention = model.config?.retentionDays ?? 90
            offloadIdle = model.config?.offloadIdleDays ?? 180
            policy = model.config?.policy ?? Policy()
            ai = model.config?.ai ?? AISettings()
            codexHomes = ai.codexHomes.joined(separator: ", ")
            claudeDirs = ai.claudeConfigDirs.joined(separator: ", ")
        }
    }
}
