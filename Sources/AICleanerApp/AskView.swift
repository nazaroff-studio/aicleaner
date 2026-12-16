import AICleanerCore
import SwiftUI

/// The folder the user asked about (opens the "Спросить ИИ" window).
struct AskTarget: Identifiable, Equatable {
    let path: String
    var id: String { path }
}

/// "What is this folder, who uses it, what if it goes to the archive?" — answered by the AI from
/// facts gathered on this Mac (dates, open files, startup items, owning app, git).
struct AskView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let target: AskTarget
    @State private var question = ""
    @State private var running = false
    @State private var evidence: FolderEvidence?
    @State private var answer: FolderExplanation?
    @State private var answeredBy: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: target.path)).resizable().frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text((target.path as NSString).lastPathComponent).font(.headline)
                    Text(target.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            HStack {
                TextField(tr("Вопрос (необязательно): что это? для кого работает? что будет, если в архив?", "Question (optional): what is this? what uses it? what happens if it goes to the archive?"), text: $question)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await ask() } }
                Button(running ? tr("Спрашиваю…", "Asking…") : tr("Спросить ИИ", "Ask AI")) { Task { await ask() } }
                    .buttonStyle(.borderedProminent).disabled(running)
            }
            if running {
                ProgressView(tr("Собираю факты (даты, открытые файлы, автозапуск, git) и спрашиваю ИИ…", "Gathering facts (dates, open files, startup items, git) and asking the AI…")).font(.caption)
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            if let a = answer {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        verdictBadge(a)
                        field(tr("Ответ", "Answer"), a.answer)
                        field(tr("Что это", "What it is"), a.what)
                        field(tr("Когда пользовались", "When it was used"), a.lastUsed)
                        field(tr("Кто пользуется", "What uses it"), a.usedBy)
                        field(tr("Если перенести в архив", "If moved to the archive"), a.ifArchived)
                        if !a.recreate.isEmpty { field(tr("Как восстановить", "How to recreate"), a.recreate) }
                        if let e = evidence { facts(e) }
                        if let by = answeredBy { Text(tr("Ответил: \(by)", "Answered by: \(by)")).font(.caption2).foregroundStyle(.tertiary) }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                Text(tr("ИИ видит имена, даты и счётчики — не содержимое файлов.", "The AI sees names, dates and counts — not file contents.")).font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button(tr("Закрыть", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: answer == nil ? 220 : 620)
        .task { await ask() }
    }

    func verdictBadge(_ a: FolderExplanation) -> some View {
        let (title, color): (String, Color) = switch a.verdict {
        case "delete": (tr("Можно удалить — воссоздаётся", "Can be deleted — it is recreated"), .green)
        case "archive": (tr("Можно в архив", "Can go to the archive"), .teal)
        case "keep": (tr("Оставить — нужна", "Keep — it is needed"), .red)
        default: (tr("Решать вам", "Your call"), .orange)
        }
        return HStack {
            Text(title).font(.headline).foregroundStyle(color)
            Text(tr("уверенность: \(["high": "высокая", "medium": "средняя", "low": "низкая"][a.confidence] ?? a.confidence)", "confidence: \(a.confidence)"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func field(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
        }
    }

    func facts(_ e: FolderEvidence) -> some View {
        var lines = [tr("\(e.size), файлов: \(e.fileCount)", "\(e.size), files: \(e.fileCount)")]
        lines.append(tr("Открыто сейчас: ", "Open now: ") + (e.openNow.isEmpty ? tr("никем", "by nothing") : e.openNow.joined(separator: ", ")))
        lines.append(tr("Упоминания в автозапуске и профилях: ", "Mentioned in startup items and profiles: ") + (e.referencedBy.isEmpty ? tr("нет", "no") : e.referencedBy.joined(separator: ", ")))
        if let app = e.owningApp { lines.append(tr("Программа: \(app)", "App: \(app)")) }
        if let repo = e.gitRepo { lines.append("Git: \(repo)" + (e.gitTracksInside == true ? tr(" — внутри код под git", " — code inside is tracked by git") : tr(" — git здесь ничего не отслеживает", " — git tracks nothing here"))) }
        if let p = e.protectedReason { lines.append(tr("Программа не трогает: \(p)", "AICleaner leaves it alone: \(p)")) }
        return field(tr("Факты с этого Mac", "Facts from this Mac"), lines.joined(separator: "\n"))
    }

    func ask() async {
        guard !running else { return }
        running = true
        error = nil
        defer { running = false }
        let settings = model.config?.ai ?? AISettings()
        guard settings.provider != .api else {
            error = tr("Вопросы по папке работают через Codex или Claude CLI — выберите их в Настройках → Советы ИИ.", "Folder questions work through the Codex or Claude CLI — choose one in Settings → AI advice.")
            return
        }
        let url = URL(fileURLWithPath: target.path)
        let config = model.config
        let q = question
        do {
            let (e, a, by) = try await Task.detached { () -> (FolderEvidence, FolderExplanation, String?) in
                guard let e = FolderEvidence.gather(url, config: config) else { throw CleanerError.notFound(url.path) }
                let adv = CLIAdvisor(settings: settings)
                return (e, try FolderExplain.ask(e, question: q, advisor: adv), adv.lastUsed)
            }.value
            evidence = e
            answer = a
            answeredBy = by
        } catch {
            self.error = "\(error)"
        }
    }
}
