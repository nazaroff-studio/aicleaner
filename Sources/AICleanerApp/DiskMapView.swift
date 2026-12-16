import AICleanerCore
import AppKit
import SwiftUI

struct DiskMapView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if let node = model.mapCurrentNode, !node.children.isEmpty || !model.mapScanning {
                MapResultView(node: node)   // usable while the rest is still being measured
            } else if model.mapScanning {
                MapScanningView()
            } else {
                MapStartView()
            }
        }
        .navigationTitle(tr("Карта диска", "Disk Map"))
    }
}

// MARK: - start: choose what to scan

struct MapStartView: View {
    @EnvironmentObject var model: AppModel
    @State private var volumes: [DiskMap.Volume] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                VStack(spacing: 8) {
                    Image(systemName: "circle.hexagongrid.fill")
                        .font(.system(size: 54, weight: .light))
                        .foregroundStyle(LinearGradient(colors: [Theme.ember, Theme.rose], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text(tr("Что занимает место?", "What is taking up space?")).font(.largeTitle.weight(.semibold))
                    Text(tr("Посчитаю размер каждой папки и покажу крупные пузырями. Только чтение — ничего не меняется.", "I will measure every folder and show the big ones as bubbles. Read-only — nothing is changed."))
                        .foregroundStyle(.secondary)
                    Toggle(isOn: $model.mapDeep) {
                        Text(tr("Deep Scan — сразу досчитывать всё, включая мелочь (медленнее)", "Deep scan — measure everything at once, small items too (slower)"))
                    }
                    .toggleStyle(.switch).controlSize(.small).padding(.top, 6)
                    Text(model.mapDeep ? tr("Каждая папка будет посчитана заново.", "Every folder will be measured again.")
                         : tr("Если место уже сканировалось: карта откроется сразу по памяти, сначала пересчитаю кэши, очищенные раньше и самые крупные папки и остановлюсь на 80% объёма — мелочь можно досчитать кнопкой.", "If this place was scanned before, the map opens from memory right away. I first re-measure caches, folders cleaned earlier and the largest folders, and stop at 80% of the space — use the button to measure the rest."))
                        .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center).frame(maxWidth: 560)
                }
                .padding(.top, 30)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 16) {
                    ScopeTile(icon: "house.fill", title: tr("Домашняя папка", "Home folder"), subtitle: tr("~ — ваши файлы и проекты", "~ — your files and projects"), tint: Theme.ember) {
                        Task { await model.scanMap(FileManager.default.homeDirectoryForCurrentUser) }
                    }
                    ScopeTile(icon: "desktopcomputer", title: tr("Весь Mac", "Whole Mac"), subtitle: macSubtitle, tint: Theme.teal) {
                        Task { await model.scanMap(DiskMap.wholeMacRoot) }
                    }
                    ForEach(volumes) { v in
                        ScopeTile(icon: v.isRemovable ? "externaldrive.fill" : "externaldrive.connected.to.line.below.fill",
                                  title: v.name, subtitle: tr("занято \(formatBytes(v.total - v.free)) из \(formatBytes(v.total))", "\(formatBytes(v.total - v.free)) of \(formatBytes(v.total)) used"),
                                  tint: Color(red: 0.55, green: 0.48, blue: 0.98)) {
                            Task { await model.scanMap(v.url) }
                        }
                    }
                    ForEach(Cleaner.cloudFolders(), id: \.url) { c in
                        ScopeTile(icon: "icloud.fill", title: c.name, subtitle: tr("сколько облако занимает на этом Mac", "how much the cloud takes on this Mac"), tint: Color(red: 0.45, green: 0.70, blue: 1.0)) {
                            Task { await model.scanMap(c.url) }
                        }
                    }
                    ForEach(Cleaner.missingCloudProviders(), id: \.name) { m in
                        ScopeTile(icon: "icloud.slash", title: m.name, subtitle: tr("не подключён — как подключить", "not connected — how to connect"), tint: Color.gray) {
                            model.explainMissingCloud(m.name, install: m.install)
                        }
                    }
                    ScopeTile(icon: "folder.fill.badge.plus", title: tr("Выбрать папку…", "Choose folder…"), subtitle: tr("любая папка или диск", "any folder or disk"), tint: Theme.rose) {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = true
                        p.canChooseFiles = false
                        p.prompt = tr("Показать карту", "Show map")
                        if p.runModal() == .OK, let u = p.url { Task { await model.scanMap(u) } }
                    }
                }
                .frame(maxWidth: 760)
            }
            .padding(30)
            .frame(maxWidth: .infinity)
        }
        .onAppear { volumes = DiskMap.externalVolumes() }
    }

    var macSubtitle: String {
        let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        guard let t = v?.volumeTotalCapacity, let f = v?.volumeAvailableCapacity else { return tr("весь системный диск", "the whole system disk") }
        return tr("занято \(formatBytes(Int64(t - f))) из \(formatBytes(Int64(t)))", "\(formatBytes(Int64(t - f))) of \(formatBytes(Int64(t))) used")
    }
}

struct ScopeTile: View {
    let icon: String
    let title: String
    let subtitle: String
    let tint: Color
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 26))
                    .foregroundStyle(tint)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(tint.opacity(0.16)))
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: 130, alignment: .leading)
            .padding(18)
            .glassCard()
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(tint.opacity(hover ? 0.7 : 0), lineWidth: 1.5))
            .scaleEffect(hover ? 1.02 : 1)
            .animation(.easeOut(duration: 0.15), value: hover)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

// MARK: - scanning

struct MapScanningView: View {
    @EnvironmentObject var model: AppModel
    @State private var spin = false

    var body: some View {
        VStack(spacing: 28) {
            ZStack {
                Circle().fill(.ultraThinMaterial).frame(width: 230, height: 230)
                    .overlay(Circle().strokeBorder(Theme.stroke))
                Circle()
                    .trim(from: 0, to: 0.72)
                    .stroke(AngularGradient(colors: [Theme.ember.opacity(0), Theme.ember, Theme.rose], center: .center),
                            style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .frame(width: 200, height: 200)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(.linear(duration: 1.4).repeatForever(autoreverses: false), value: spin)
                VStack(spacing: 4) {
                    Text(formatBytes(model.mapBytes)).font(.title.weight(.semibold).monospacedDigit())
                    Text(tr("\(model.mapItems.grouped) объектов", "\(model.mapItems.grouped) items")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .shadow(color: Theme.ember.opacity(0.25), radius: 40)
            Text(tr("Считаю размеры…", "Measuring sizes…")).font(.title2.weight(.semibold))
            Text(model.mapCurrent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 620)
            Button(tr("Остановить", "Stop")) { model.stopMap() }.buttonStyle(GlowButtonStyle(color: Theme.rose))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { spin = true }
    }
}

// MARK: - status of a running / stopped smart scan

struct MapStatusBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let st = model.mapStatus, model.mapScanning || st.stoppedAtCoverage || (!st.complete && st.rememberedFrom != nil) {
            HStack(spacing: 12) {
                if model.mapScanning { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title(st)).font(.callout.weight(.semibold))
                    Text(detail(st)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if model.mapScanning {
                    Button(tr("Остановить", "Stop")) { model.stopMap() }
                } else if !st.complete {
                    Button { Task { await model.continueMap() } } label: {
                        Label(tr("Досчитать остальное", "Measure the rest"), systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .help(tr("Пересчитать и мелкие папки, которые сейчас показаны по прошлому скану (~)", "Also re-measure the small folders now shown from the previous scan (~)"))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .glassCard(radius: 12)
        }
    }

    func pct(_ st: SmartMapScan.Status) -> String { st.coverage.map { "\(Int(($0 * 100).rounded()))%" } ?? "—" }

    func title(_ st: SmartMapScan.Status) -> String {
        if model.mapScanning {
            switch st.phase {
            case .recall, .priority: return tr("Пересчитываю крупное: \(st.unitsDone) из \(st.unitsTotal) · пересчитано \(pct(st)) объёма", "Re-measuring the large folders: \(st.unitsDone) of \(st.unitsTotal) · \(pct(st)) of the space done")
            default: return st.rememberedFrom != nil && !st.complete
                ? tr("Досчитываю остальное: \(st.unitsDone) из \(st.unitsTotal)", "Measuring the rest: \(st.unitsDone) of \(st.unitsTotal)")
                : tr("Считаю: готово \(st.unitsDone) из \(st.unitsTotal) папок верхнего уровня", "Measuring: \(st.unitsDone) of \(st.unitsTotal) top-level folders done")
            }
        }
        if st.stoppedAtCoverage { return tr("Пересчитано \(pct(st)) объёма — этого хватает, чтобы найти крупное", "\(pct(st)) of the space re-measured — enough to find the big items") }
        return tr("Скан остановлен — часть размеров по прошлому скану", "Scan stopped — some sizes are from the previous scan")
    }

    func detail(_ st: SmartMapScan.Status) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: tr("ru_RU", "en_US"))
        f.dateFormat = "d MMM, HH:mm"
        let memo = st.rememberedFrom.map { tr("Остальное (~) — по скану от \(f.string(from: $0)).", "The rest (~) is from the scan of \(f.string(from: $0)).") } ?? ""
        if model.mapScanning { return (st.current.isEmpty ? model.mapCurrent : st.current) }
        return memo + tr(" Мелкие папки досчитываются по кнопке; Deep Scan — всё сразу.", " Small folders are measured with the button; Deep scan measures everything at once.")
    }
}

// MARK: - result: list + bubbles

struct MapResultView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    @State private var hovered: String?

    var body: some View {
        VStack(spacing: 14) {
            breadcrumb
            MapStatusBanner()
            HStack(alignment: .top, spacing: 16) {
                MapList(node: node, hovered: $hovered).frame(width: 360)
                BubbleChart(node: node, hovered: $hovered)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer
        }
        .padding(18)
    }

    var breadcrumb: some View {
        HStack(spacing: 8) {
            Button { model.mapBack() } label: { Image(systemName: "chevron.left") }.disabled(model.mapStack.count < 2)
            Button { model.mapGoForward() } label: { Image(systemName: "chevron.right") }.disabled(model.mapForward.isEmpty)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(model.mapStack.enumerated()), id: \.offset) { i, n in
                        if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                        Button(n.name) { model.mapJump(to: n) }
                            .buttonStyle(.plain)
                            .font(i == model.mapStack.count - 1 ? .headline : .body)
                            .foregroundStyle(i == model.mapStack.count - 1 ? Color.primary : Color.secondary)
                    }
                }
            }
            Spacer()
            Button { model.stopMap(); model.mapTree = nil; model.mapStack = []; model.mapStatus = nil } label: {
                Label(tr("Новое сканирование", "New scan"), systemImage: "arrow.counterclockwise")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassCard(radius: 14)
    }

    var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(node.name) — \(formatBytes(node.size))").font(.headline)
                Text(tr("\(node.fileCount.grouped) файлов", "\(node.fileCount.grouped) \(node.fileCount == 1 ? "file" : "files")") + (node.unreadable > 0 ? tr(" · без доступа: \(node.unreadable) папок", " · no access: \(node.unreadable) \(node.unreadable == 1 ? "folder" : "folders")") : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(tr("Показать в Finder", "Show in Finder")) { revealInFinder(node.path) }
            let why = model.cleanBlockReason(node)
            Button {
                model.cleanFromMap(node)
            } label: {
                Label(tr("Почистить эту папку", "Clean up this folder"), systemImage: "sparkles")
            }
            .buttonStyle(GlowButtonStyle())
            .disabled(why != nil)
            .opacity(why == nil ? 1 : 0.45)
            .help(why ?? tr("Откроется «Очистка» с этой папкой и сразу начнётся сканирование (только просмотр)", "Opens Cleanup with this folder and starts a scan right away (view only)"))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .glassCard(radius: 14)
    }
}

struct MapList: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    @Binding var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: IconCache.icon(node.path)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).font(.title3.weight(.semibold)).lineLimit(1)
                    Text(tr("\(formatBytes(node.size)) · \(node.fileCount.grouped) файлов", "\(formatBytes(node.size)) · \(node.fileCount.grouped) \(node.fileCount == 1 ? "file" : "files")")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            Divider().opacity(0.4)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(node.children) { c in
                        MapRow(node: c, parentSize: node.size, hovered: $hovered)
                    }
                    if node.otherSize > 0 {
                        HStack {
                            Image(systemName: "ellipsis.circle").frame(width: 26)
                            Text(tr("Прочее — \(node.otherCount.grouped) мелких", "Other — \(node.otherCount.grouped) small \(node.otherCount == 1 ? "item" : "items")")).foregroundStyle(.secondary)
                            Spacer()
                            Text(formatBytes(node.otherSize)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                }
                .padding(6)
            }
        }
        .glassCard()
    }
}

struct MapRow: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let parentSize: Int64
    @Binding var hovered: String?

    var body: some View {
        let share = parentSize > 0 ? Double(node.size) / Double(parentSize) : 0
        Button { model.openMap(node) } label: {
            HStack(spacing: 10) {
                Image(nsImage: IconCache.icon(node.path)).resizable().frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(node.name).lineLimit(1).truncationMode(.middle)
                    GeometryReader { g in
                        Capsule().fill(Color.white.opacity(0.08))
                            .overlay(alignment: .leading) {
                                Capsule().fill(LinearGradient(colors: [Theme.ember, Theme.rose], startPoint: .leading, endPoint: .trailing))
                                    .frame(width: max(3, g.size.width * share))
                            }
                    }
                    .frame(height: 4)
                }
                Text((node.estimated ? "~" : "") + formatBytes(node.size)).monospacedDigit().frame(width: 84, alignment: .trailing)
                    .foregroundStyle(node.estimated ? .secondary : .primary)
                    .help(node.estimated ? tr("по прошлому сканированию — ещё не пересчитано", "from the previous scan — not re-measured yet") : "")
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(node.isDirectory ? .tertiary : .quaternary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(hovered == node.id ? Color.white.opacity(0.09) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? node.id : (hovered == node.id ? nil : hovered) }
        .contextMenu { MapContextMenu(node: node) }
    }
}

struct MapContextMenu: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    var body: some View {
        if node.isDirectory { Button(tr("Открыть на карте", "Open on the map")) { model.openMap(node) } }
        Button(tr("Спросить ИИ: что это и что будет, если в архив?", "Ask AI: what is this, and what happens if it goes to the archive?")) { model.askTarget = AskTarget(path: node.path) }
        Button(tr("Показать в Finder", "Show in Finder")) { revealInFinder(node.path) }
        if node.isDirectory {
            Button(tr("Почистить эту папку", "Clean up this folder")) { model.cleanFromMap(node) }.disabled(model.cleanBlockReason(node) != nil)
        }
    }
}

struct BubbleChart: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    @Binding var hovered: String?

    var items: [DiskNode] { Array(node.children.prefix(28)) }

    var body: some View {
        GeometryReader { g in
            let values = items.map { Double($0.size) } + (node.otherSize > 0 ? [Double(node.otherSize)] : [])
            let circles = BubblePack.pack(values)
            let layout = fit(circles, in: g.size)
            ZStack {
                ForEach(Array(layout.enumerated()), id: \.offset) { i, c in
                    if i < items.count {
                        Bubble(node: items[i], color: Theme.bubble[i % Theme.bubble.count], radius: c.r,
                               highlighted: hovered == items[i].id)
                            .position(x: c.x, y: c.y)
                            .onHover { hovered = $0 ? items[i].id : (hovered == items[i].id ? nil : hovered) }
                            .onTapGesture { model.openMap(items[i]) }
                            .contextMenu { MapContextMenu(node: items[i]) }
                    } else {
                        OtherBubble(size: node.otherSize, count: node.otherCount, radius: c.r).position(x: c.x, y: c.y)
                    }
                }
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.8), value: node.id)
        }
        .padding(6)
    }

    /// Scale the abstract packing into the view with a little margin.
    func fit(_ cs: [BubblePack.Circle], in size: CGSize) -> [BubblePack.Circle] {
        guard !cs.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let minX = cs.map { $0.x - $0.r }.min()!, maxX = cs.map { $0.x + $0.r }.max()!
        let minY = cs.map { $0.y - $0.r }.min()!, maxY = cs.map { $0.y + $0.r }.max()!
        let w = Double(size.width), h = Double(size.height)
        let k: Double = min(w / (maxX - minX), h / (maxY - minY)) * 0.96
        let ox: Double = (w - (maxX - minX) * k) / 2 - minX * k
        let oy: Double = (h - (maxY - minY) * k) / 2 - minY * k
        return cs.map { BubblePack.Circle(x: $0.x * k + ox, y: $0.y * k + oy, r: $0.r * k * 0.97) }
    }
}

struct Bubble: View {
    let node: DiskNode
    let color: Color
    let radius: Double
    let highlighted: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [color.opacity(0.42), color.opacity(0.14), Color.white.opacity(0.04)],
                                     center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: radius * 1.2))
            Circle().fill(.ultraThinMaterial).opacity(0.35)
            Circle().strokeBorder(LinearGradient(colors: [Color.white.opacity(0.55), color.opacity(0.25), Color.white.opacity(0.08)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2)
            // glass highlight
            Ellipse().fill(LinearGradient(colors: [Color.white.opacity(0.18), .clear], startPoint: .top, endPoint: .bottom))
                .frame(width: radius * 0.75, height: radius * 0.32)
                .offset(x: -radius * 0.22, y: -radius * 0.62)
                .blur(radius: 3)
            if radius > 34 {
                VStack(spacing: radius > 70 ? 6 : 2) {
                    Image(nsImage: IconCache.icon(node.path)).resizable()
                        .frame(width: min(radius * 0.55, 64), height: min(radius * 0.55, 64))
                    Text(node.name).font(.system(size: max(10, min(radius / 5, 17)), weight: .semibold)).lineLimit(1)
                        .frame(maxWidth: radius * 1.6)
                    if radius > 52 {
                        Text(formatBytes(node.size)).font(.system(size: max(10, min(radius / 6.5, 15)))).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(width: radius * 2, height: radius * 2)
        .scaleEffect(highlighted ? 1.04 : 1)
        .shadow(color: color.opacity(highlighted ? 0.55 : 0.25), radius: highlighted ? 22 : 12)
        .animation(.easeOut(duration: 0.15), value: highlighted)
        .help("\(node.name) — \(formatBytes(node.size))")
    }
}

struct OtherBubble: View {
    let size: Int64
    let count: Int
    let radius: Double
    var body: some View {
        ZStack {
            Circle().fill(Color.white.opacity(0.05))
            Circle().strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            if radius > 30 {
                VStack(spacing: 2) {
                    Text(tr("Прочее", "Other")).font(.caption.weight(.semibold))
                    Text(formatBytes(size)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: radius * 2, height: radius * 2)
        .help(tr("\(count) мелких объектов — \(formatBytes(size))", "\(count) small \(count == 1 ? "item" : "items") — \(formatBytes(size))"))
    }
}
