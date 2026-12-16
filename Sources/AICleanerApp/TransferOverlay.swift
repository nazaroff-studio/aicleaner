import AICleanerCore
import SwiftUI

/// Progress of a move into the archive. Short: one bar and one line. Detailed: the stages of the
/// object being moved, every working thread with its file, and the list of all objects.
struct TransferOverlay: View {
    @EnvironmentObject var model: AppModel
    let t: TransferMonitor.Snapshot

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(tr("Переношу в архив", "Moving to the archive")).font(.headline)
                    Spacer()
                    Picker("", selection: $model.transferDetailed) {
                        Text(tr("Кратко", "Brief")).tag(false)
                        Text(tr("Подробно", "Detailed")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                }
                ProgressView(value: fraction)
                Text(summary).font(.callout).monospacedDigit()
                if let c = t.current, t.rows.indices.contains(c) {
                    HStack(spacing: 6) {
                        Text(tr("Сейчас:", "Now:")).foregroundStyle(.secondary)
                        Text(t.rows[c].name).lineLimit(1).truncationMode(.middle)
                        Text("— \(currentLine)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.callout)
                }
                if model.transferDetailed {
                    Divider()
                    StageStrip(stage: t.stage)
                    ThreadsView(t: t)
                    Divider()
                    ItemsList(t: t)
                }
                HStack {
                    Text(tr("Оригиналы удаляются только после проверки копии", "Originals are deleted only after the copy is verified")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(t.stopping ? tr("Останавливаю после текущего…", "Stopping after the current one…") : tr("Остановить", "Stop")) { model.stopTransfer() }
                        .disabled(t.stopping)
                        .help(tr("Текущий объект будет перенесён и проверен до конца, следующие не начнутся", "The current item is moved and verified to the end; the next ones will not start"))
                }
            }
            .padding(24)
            .frame(width: model.transferDetailed ? 760 : 500)
            .background(RoundedRectangle(cornerRadius: 16).fill(.background).shadow(radius: 20))
            .animation(.easeInOut(duration: 0.2), value: model.transferDetailed)
        }
    }

    private var fraction: Double { t.bytesTotal > 0 ? min(1, Double(t.bytesDone) / Double(t.bytesTotal)) : 0 }

    private var summary: String {
        var parts = [tr("\(min(t.processed + (t.current == nil ? 0 : 1), t.rows.count)) из \(t.rows.count)", "\(min(t.processed + (t.current == nil ? 0 : 1), t.rows.count)) of \(t.rows.count)"),
                     tr("\(formatBytes(t.bytesDone)) из \(formatBytes(t.bytesTotal))", "\(formatBytes(t.bytesDone)) of \(formatBytes(t.bytesTotal))")]
        if t.rate > 0 { parts.append(tr("\(formatBytes(Int64(t.rate)))/с", "\(formatBytes(Int64(t.rate)))/s")) }
        if let eta = t.eta { parts.append(tr("осталось \(Self.duration(eta))", "\(Self.duration(eta)) left")) }
        return parts.joined(separator: " · ")
    }

    private var currentLine: String {
        switch t.stage {
        case .copy?: return t.itemSize > 0 ? tr("копирование \(min(100, Int(Double(t.itemCopied) / Double(t.itemSize) * 100)))%", "copying \(min(100, Int(Double(t.itemCopied) / Double(t.itemSize) * 100)))%") : tr("копирование", "copying")
        case .verify?: return t.itemSize > 0 ? tr("сверка \(min(100, Int(Double(t.itemVerified) / Double(2 * t.itemSize) * 100)))%", "verifying \(min(100, Int(Double(t.itemVerified) / Double(2 * t.itemSize) * 100)))%") : tr("сверка", "verifying")
        case let s?: return s.title.lowercased()
        case nil: return ""
        }
    }

    static func duration(_ s: TimeInterval) -> String {
        if s < 60 { return tr("~\(max(1, Int(s))) с", "~\(max(1, Int(s))) s") }
        if s < 3600 { return tr("~\(Int(s / 60)) мин", "~\(Int(s / 60)) min") }
        return tr("~\(Int(s / 3600)) ч \(Int(s.truncatingRemainder(dividingBy: 3600) / 60)) мин", "~\(Int(s / 3600)) h \(Int(s.truncatingRemainder(dividingBy: 3600) / 60)) min")
    }
}

/// Проверка → Копирование → Сверка → Удаление оригинала → Ссылки и заглушка, for the current object.
private struct StageStrip: View {
    let stage: TransferMonitor.Stage?
    var body: some View {
        let all = TransferMonitor.Stage.allCases
        let at = stage.flatMap { all.firstIndex(of: $0) } ?? -1
        HStack(spacing: 6) {
            ForEach(Array(all.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 4) {
                    Image(systemName: i < at ? "checkmark.circle.fill" : i == at ? "arrow.triangle.2.circlepath.circle.fill" : "circle")
                    Text(s.title).lineLimit(1).fixedSize()
                }
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(Capsule().fill(i == at ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.08)))
                .foregroundStyle(i <= at ? .primary : .secondary)
                if i < all.count - 1 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
            }
        }
    }
}

/// Every thread: what it does and on which file. Free slots stay visible, so the list does not jump.
private struct ThreadsView: View {
    let t: TransferMonitor.Snapshot
    var body: some View {
        let busy = t.lanes.count
        let slots = max(t.lanes.last?.id ?? 0, t.stage == .copy ? t.workerLimit : 0, 1)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tr("Потоки: работают \(busy)", "Threads: \(busy) working")).font(.subheadline.weight(.semibold))
                if t.workerMax > 0 {
                    Text(tr("· на запись не больше \(t.workerLimit) из \(t.workerMax), подбирается по скорости диска", "· writing: at most \(t.workerLimit) of \(t.workerMax), tuned to disk speed"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(1...slots, id: \.self) { slot in
                let lane = t.lanes.first { $0.id == slot }
                HStack(spacing: 8) {
                    Text("\(slot)").font(.caption.monospacedDigit()).frame(width: 18, alignment: .trailing).foregroundStyle(.secondary)
                    if let lane {
                        Text(lane.task).font(.caption).foregroundStyle(color(lane.task)).frame(width: 110, alignment: .leading)
                        Text(lane.file).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        if lane.total >= 1 << 20 {
                            ProgressView(value: min(1, Double(lane.done) / Double(lane.total))).frame(width: 90)
                        }
                        Text(formatBytes(lane.total)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .trailing)
                    } else {
                        Text(tr("свободен", "idle")).font(.caption).foregroundStyle(.tertiary)
                        Spacer()
                    }
                }
                .frame(height: 16)
            }
        }
    }

    private func color(_ task: String) -> Color {
        task == tr("копия", "copying") ? .orange : task == tr("сверка копии", "verifying the copy") ? .teal : .purple
    }
}

private struct ItemsList: View {
    let t: TransferMonitor.Snapshot
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(t.rows) { r in
                        HStack(spacing: 8) {
                            icon(r.result)
                            Text(r.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(status(r.result)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: 260, alignment: .trailing)
                            Text(formatBytes(r.size)).monospacedDigit().foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                        }
                        .font(.caption)
                        .id(r.id)
                    }
                }
            }
            .frame(height: 170)
            .onChange(of: t.current) { c in if let c { withAnimation { proxy.scrollTo(c, anchor: .center) } } }
        }
    }

    @ViewBuilder private func icon(_ r: TransferMonitor.Result) -> some View {
        switch r {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .active: Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Color.accentColor)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped: Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    private func status(_ r: TransferMonitor.Result) -> String {
        switch r {
        case .pending: return tr("ждёт", "waiting")
        case .active(let s): return s.title.lowercased()
        case .done: return tr("в архиве", "in the archive")
        case .skipped(let n), .failed(let n): return n
        }
    }
}
