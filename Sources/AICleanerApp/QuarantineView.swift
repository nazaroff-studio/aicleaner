import AICleanerCore
import AppKit
import SwiftUI

struct QuarantineView: View {
    @EnvironmentObject var model: AppModel
    @State private var search = ""
    @State private var confirmPurge = false
    @State private var open: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            if case .unavailable(let why) = model.disk {
                Banner(icon: "externaldrive.badge.xmark", color: .red, text: tr("Диск архива не подключён. \(why)", "The archive disk is not connected. \(why)"))
            }
            if model.batches.isEmpty {
                Empty(icon: "archivebox", title: tr("Архив пуст", "The archive is empty"),
                      text: tr("Здесь появятся партии с датой. Каждый файл можно вернуть на старое место одним нажатием.", "Dated batches will appear here. Any file can go back to its old place with one click.")) { EmptyView() }
            } else {
                list
                Divider()
                footer
            }
        }
        .navigationTitle(tr("Архив", "Archive"))
        .searchable(text: $search, prompt: tr("Найти файл в архиве", "Find a file in the archive"))
        .onAppear { model.reloadBatches(); open = Set(model.batches.prefix(1).map(\.batchId)) }
        .alert(tr("Удалить навсегда \(model.due.count) объектов (\(formatBytes(model.due.reduce(0) { $0 + $1.item.size })))?", "Delete \(model.due.count) \(model.due.count == 1 ? "item" : "items") permanently (\(formatBytes(model.due.reduce(0) { $0 + $1.item.size })))?"),
               isPresented: $confirmPurge) {
            Button(tr("Удалить навсегда", "Delete permanently"), role: .destructive) { let list = model.due; Task { await model.purge(list) } }
            Button(tr("Отмена", "Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Срок хранения в архиве у них истёк. Это удаление без корзины — вернуть будет нельзя.\n\n", "Their time in the archive is up. This deletes them without the Trash, and they cannot be restored.\n\n")
                 + model.due.prefix(12).map { "• \($0.item.name)" }.joined(separator: "\n")
                 + (model.due.count > 12 ? tr("\n… и ещё \(model.due.count - 12)", "\n… and \(model.due.count - 12) more") : ""))
        }
    }

    var filtered: [Manifest] {
        guard !search.isEmpty else { return model.batches }
        let q = search.lowercased()
        return model.batches.compactMap { m in
            var m = m
            m.items = m.items.filter { $0.name.lowercased().contains(q) || $0.originalPath.lowercased().contains(q) }
            return m.items.isEmpty ? nil : m
        }
    }

    var list: some View {
        List {
            ForEach(filtered, id: \.batchId) { m in
                SwiftUI.Section {
                    if open.contains(m.batchId) || !search.isEmpty {
                        ForEach(m.items, id: \.id) { e in QuarantineRow(batch: m, e: e) }
                    }
                } header: {
                    BatchHeader(m: m, filtered: !search.isEmpty, open: Binding(
                        get: { open.contains(m.batchId) || !search.isEmpty },
                        set: { if $0 { open.insert(m.batchId) } else { open.remove(m.batchId) } }))
                }
            }
        }
        .listStyle(.inset)
        .glassList()
    }

    var footer: some View {
        HStack {
            let total = model.batches.reduce(Int64(0)) { $0 + $1.activeSize }
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("В архиве: \(formatBytes(total))", "In the archive: \(formatBytes(total))")).font(.headline)
                Text(model.due.isEmpty ? tr("Ни у чего срок ещё не истёк", "Nothing has expired yet") : tr("Срок истёк у \(model.due.count) объектов", "\(model.due.count) \(model.due.count == 1 ? "item has" : "items have") expired"))
                    .font(.caption).foregroundStyle(model.due.isEmpty ? Color.secondary : Color.red)
            }
            Spacer()
            if let root = model.config?.quarantineRoot {
                Button(tr("Открыть в Finder", "Open in Finder")) { NSWorkspace.shared.open(URL(fileURLWithPath: root)) }
            }
            Button(role: .destructive) { confirmPurge = true } label: {
                Label(tr("Удалить просроченное…", "Delete expired…"), systemImage: "trash")
            }
            .disabled(model.due.isEmpty || !isReady)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    var isReady: Bool { if case .ready = model.disk { return true } else { return false } }
}

struct BatchHeader: View {
    @EnvironmentObject var model: AppModel
    let m: Manifest
    /// When a search is active `m.items` holds only the matches; restore exactly those.
    let filtered: Bool
    @Binding var open: Bool

    var body: some View {
        let active = m.items.filter { $0.status == .quarantined }
        let expired = m.purgeAfter <= Date()
        HStack(spacing: 8) {
            Button { open.toggle() } label: {
                Image(systemName: "chevron.right").rotationEffect(.degrees(open ? 90 : 0))
            }
            .buttonStyle(.plain)
            Image(systemName: "calendar").foregroundStyle(.secondary)
            Text(AppModel.date.string(from: m.createdAt)).font(.headline)
            Text(tr("\(active.count) в архиве · \(formatBytes(m.activeSize))", "\(active.count) in the archive · \(formatBytes(m.activeSize))")).foregroundStyle(.secondary)
            Spacer()
            Text(expired ? tr("срок истёк", "expired") : tr("удалится после \(AppModel.date.string(from: m.purgeAfter))", "deleted after \(AppModel.date.string(from: m.purgeAfter))"))
                .font(.caption)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill((expired ? Color.red : Color.secondary).opacity(0.12)))
            if !active.isEmpty {
                Button(filtered ? tr("Вернуть найденные (\(active.count))", "Restore found (\(active.count))") : tr("Вернуть всё", "Restore all")) {
                    let ids = active.map(\.id)
                    Task { await model.restore(batchId: m.batchId, ids: ids) }
                }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

struct QuarantineRow: View {
    @EnvironmentObject var model: AppModel
    let batch: Manifest
    let e: ManifestItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: e.isDirectory ? "folder.fill" : "doc.fill")
                .foregroundStyle(e.status == .quarantined ? Color.orange : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(e.name).lineLimit(1).truncationMode(.middle)
                    StatusPill(status: e.status)
                    if e.aliasPath != nil && e.status == .quarantined {
                        Label(tr("ссылка на месте", "link in place"), systemImage: "link").font(.caption2.weight(.medium)).foregroundStyle(.blue)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.blue.opacity(0.12)))
                            .help(tr("На старом месте лежит ссылка: поиск её находит, двойной щелчок открывает файл отсюда. Удалится, только если к нему не обращались \(model.config?.offloadIdleDays ?? 180) дней.", "A link sits in the old place: search finds it, and a double-click opens the file from here. It is deleted only if the file is not used for \(model.config?.offloadIdleDays ?? 180) days."))
                    }
                }
                Text("← " + e.originalPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let r = e.restoredTo { Text(tr("возвращён в ", "restored to ") + r).font(.caption).foregroundStyle(.green).lineLimit(1).truncationMode(.middle) }
                if let note = e.note { Text(note).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                if e.status == .quarantined, let why = e.reasons.first {
                    Text(why).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer()
            Text(formatBytes(e.size)).monospacedDigit().foregroundStyle(.secondary)
            if e.status == .quarantined {
                Button(tr("Вернуть", "Restore")) { Task { await model.restore(batchId: batch.batchId, ids: [e.id]) } }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            if e.status == .quarantined, let root = model.config?.quarantineRoot {
                Button(tr("Показать в архиве", "Show in archive")) {
                    revealInFinder(URL(fileURLWithPath: root).appendingPathComponent(batch.batchId).appendingPathComponent(e.storedRelPath).path)
                }
            }
            if let r = e.restoredTo { Button(tr("Показать возвращённый", "Show restored")) { revealInFinder(r) } }
        }
    }
}

struct StatusPill: View {
    let status: ItemStatus
    var body: some View {
        let (t, c): (String, Color) = {
            switch status {
            case .quarantined: return (tr("в архиве", "in archive"), .orange)
            case .restored: return (tr("возвращён", "restored"), .green)
            case .purged: return (tr("удалён", "deleted"), .secondary)
            case .failed: return (tr("оставлен на месте", "left in place"), .red)
            case .moving, .verified: return (tr("прерван", "interrupted"), .red)
            }
        }()
        Text(t).font(.caption2.weight(.medium)).foregroundStyle(c)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(c.opacity(0.12)))
    }
}

struct Banner: View {
    let icon: String
    let color: Color
    let text: String
    var body: some View {
        HStack {
            Image(systemName: icon)
            Text(text).font(.callout)
            Spacer()
        }
        .foregroundStyle(color)
        .padding(10)
        .background(color.opacity(0.1))
    }
}
