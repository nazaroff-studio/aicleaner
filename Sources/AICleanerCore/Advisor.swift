import Foundation

/// What the AI sees about a file. Only metadata: name, type, size, ages. Never contents or full paths.
public struct AdviceInput: Codable, Sendable {
    public let id: Int
    public let name: String
    public let category: String
    public let isFolder: Bool
    public let fileCount: Int
    public let sizeMB: Double
    public let idleDays: Int
    public let idleThresholdDays: Int
    public let ageDays: Int?
    public let timesOpened: Int?
    public let ruleVerdict: String
    public let ruleReasons: [String]
    /// Where it lives, relative to the home folder ("~/Downloads/x"); never the account name.
    public var path: String? = nil
    /// Data inside a git working tree that git does not track (the code itself is never offered).
    public var gitUntracked: Bool? = nil
    /// For folders: what is inside (names and counts only).
    public var folder: FolderProfile? = nil
    /// A whole git project: its git state (branch, uncommitted, unpushed, remote).
    public var gitProject: String? = nil
}

public struct Advice: Codable, Sendable {
    public let id: Int
    public let verdict: String  // quarantine | review | keep
    public let reason: String
    /// The whole thing is recreated by a tool from files kept elsewhere (node_modules, build output, caches).
    public var regenerable: Bool? = nil
    /// How to get it back if it is ever needed ("npm install в ~/Projects/app"); empty when not regenerable.
    public var recreate: String? = nil

    public init(id: Int, verdict: String, reason: String, regenerable: Bool? = nil, recreate: String? = nil) {
        self.id = id
        self.verdict = verdict
        self.reason = reason
        self.regenerable = regenerable
        self.recreate = recreate
    }
}

public protocol Advisor {
    func advise(_ inputs: [AdviceInput]) async throws -> [Advice]
}

public enum AdvisorMerge {
    /// Rules gate, AI refines. The AI may always make a verdict safer (→ review/keep).
    /// It may promote to quarantine only items that already passed the idle threshold.
    /// Protected items are never sent and never changed.
    public static func apply(_ advice: [Advice], to assessments: inout [Assessment], ids: [Int: Int]) {
        // If the model answered twice for one id, the safest answer wins.
        let rank = ["keep": 0, "review": 1, "quarantine": 2]
        var best: [Int: Advice] = [:]
        for a in advice where rank[a.verdict] != nil {
            if let old = best[a.id], rank[old.verdict]! <= rank[a.verdict]! { continue }
            best[a.id] = a
        }
        for (id, a) in best {
            guard let idx = ids[id], assessments.indices.contains(idx) else { continue }
            var x = assessments[idx]
            guard x.verdict != .protected else { continue }
            let wanted: Verdict
            switch a.verdict {
            case "keep": wanted = .keep
            case "review": wanted = x.verdict == .keep ? .keep : .review
            default:
                wanted = (x.aiMayPromote && x.idleDays >= x.idleThreshold) ? .quarantine : x.verdict
            }
            x.aiVerdict = a.verdict
            let recreate = a.recreate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if a.regenerable == true && !recreate.isEmpty { x.aiRecreate = recreate }
            if a.verdict == "quarantine" && wanted != .quarantine {
                x.reasons.append(tr("ИИ предлагал архив, но правила защиты не позволили", "AI suggested the archive, but protection rules did not allow it"))
            } else {
                x.aiReason = a.reason + (x.aiRecreate.map { tr(" Восстановить: \($0).", " Recreate: \($0).") } ?? "")
            }
            x.verdict = wanted
            assessments[idx] = x
        }
    }

    /// `profiles`: look inside folders (names and counts only) so the AI can tell a cache from someone's work.
    public static func inputs(for assessments: [Assessment], now: Date = Date(), profiles: Bool = false) -> (inputs: [AdviceInput], ids: [Int: Int]) {
        var inputs: [AdviceInput] = []
        var ids: [Int: Int] = [:]
        for (idx, a) in assessments.enumerated() where a.verdict != .protected {
            let id = inputs.count + 1
            ids[id] = idx
            var input = AdviceInput(
                id: id, name: a.item.name, category: a.category.rawValue, isFolder: a.item.isDirectory,
                fileCount: a.item.fileCount, sizeMB: (Double(a.item.size) / 1_048_576 * 10).rounded() / 10,
                idleDays: a.idleDays, idleThresholdDays: a.idleThreshold,
                ageDays: a.item.created.map { Int(now.timeIntervalSince($0) / 86_400) },
                timesOpened: a.item.useCount, ruleVerdict: a.verdict.rawValue, ruleReasons: a.reasons)
            if profiles {
                input.path = aiPath(a.item.path)
                input.gitUntracked = a.item.repoRoot != nil ? true : nil
                input.gitProject = a.item.gitProject ? (a.item.gitSummary ?? "git") : nil
                if a.item.isDirectory && !a.item.isPackage {
                    input.folder = autoreleasepool { FolderProfile.build(URL(fileURLWithPath: a.item.path), now: now) }
                }
            }
            inputs.append(input)
        }
        return (inputs, ids)
    }
}

/// The instructions and answer format shared by every way of asking the AI (API or a local CLI).
public enum AdvisorPrompt {
    public static let system = """
    Ты помогаешь чистить диск Mac. Ничего не удаляется сразу: выбранное уходит в архив с датой \
    и возвращается одной командой. Тебе дают только метаданные: имя, путь от домашней папки (~), тип, \
    размер, сколько дней не использовался, сколько раз открывался, вердикт правил; для папок — \
    имена верхних элементов, частоты расширений, найденные маркеры (package.json, node_modules/, .git/, \
    .env, *.pem…), файлы проекта рядом с папкой (siblingProjectFiles) и давность последнего изменения внутри. Содержимого файлов ты не видишь.
    Для каждого объекта верни verdict:
    - quarantine — можно убрать: почти наверняка не нужен (установщики уже установленных программ, \
    дубликаты, недокачанное, временные выгрузки, старые архивы рядом с распакованной папкой) ИЛИ \
    целиком воссоздаётся инструментом из файлов, которые остаются (node_modules, .venv, __pycache__, \
    build/dist/target, DerivedData, Pods, кэши);
    - review — неясно, пусть решит человек: личные документы, договоры, сканы, фото, ключи и пароли, \
    резервные копии, исходный код и проекты (package.json, Cargo.toml, *.xcodeproj и т. п. без .git — \
    это чья-то работа), всё, что нельзя скачать или собрать заново;
    - keep — скорее нужен (менялся недавно, часто открывается, похоже на рабочую папку).
    regenerable = true, только если объект целиком воссоздаётся командой из исходников, которые \
    остаются на месте (например, node_modules или .venv, когда в siblingProjectFiles есть package.json, \
    pyproject.toml, uv.lock или requirements.txt); тогда в recreate — короткая \
    команда и где её запустить. Иначе regenerable = false и recreate — пустая строка.
    Признаки секретов (.env, *.pem, *.key, id_rsa, *.kdbx) — никогда не quarantine, только review. \
    Если папка выглядит как проект с исходниками без git — не quarantine. \
    gitProject задан — это целый git-проект (уедет целиком с историей, на месте останется заглушка с \
    README/AGENTS.md/CLAUDE.md). Отметить его сам ты не можешь, решает человек: verdict review, если \
    проект выглядит брошенным (давно не менялся, всё отправлено на сервер, или это черновик/эксперимент), \
    иначе keep; в reason — коротко почему (и предупреди, если есть неотправленные коммиты или нет remote). \
    gitUntracked = true значит: это данные внутри git-репозитория, которые git не отслеживает (код не трогается).
    Сомневаешься — review. reason — одна короткая фраза \(tr("по-русски", "in English")), без ссылок на правила.
    """

    public static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "items": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "integer"],
                        "verdict": ["type": "string", "enum": ["quarantine", "review", "keep"]],
                        "reason": ["type": "string"],
                        "regenerable": ["type": "boolean"],
                        "recreate": ["type": "string"],
                    ],
                    "required": ["id", "verdict", "reason", "regenerable", "recreate"],
                    "additionalProperties": false,
                ],
            ]
        ],
        "required": ["items"],
        "additionalProperties": false,
    ]

    public static func schemaJSON() -> String {
        String(data: try! JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]), encoding: .utf8)!
    }

    public static func userMessage(_ chunk: [AdviceInput]) throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return "Объекты:\n" + String(data: try enc.encode(chunk), encoding: .utf8)!
    }

    struct Wrapper: Decodable { let items: [Advice] }

    /// The answer as JSON text, tolerating a ```json fence around it.
    static func decode(_ text: String) throws -> [Advice] {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            t = t.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
            if let r = t.range(of: "```", options: .backwards) { t = String(t[..<r.lowerBound]) }
        }
        do { return try JSONDecoder().decode(Wrapper.self, from: Data(t.utf8)).items }
        catch { throw CleanerError.ai(tr("ответ ИИ не в ожидаемом формате: \(t.prefix(200))", "the AI answer is not in the expected format: \(t.prefix(200))")) }
    }
}

/// Claude via the Messages API (raw HTTPS: there is no official Swift SDK).
public struct ClaudeAdvisor: Advisor {
    public var apiKey: String
    public var model = "claude-opus-5-5"
    public var batchSize = 80
    public var endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    public init(apiKey: String) { self.apiKey = apiKey }

    public static func fromEnvironment() -> ClaudeAdvisor? {
        guard let k = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !k.isEmpty else { return nil }
        return ClaudeAdvisor(apiKey: k)
    }

    static var system: String { AdvisorPrompt.system }
    static var schema: [String: Any] { AdvisorPrompt.schema }

    public func advise(_ inputs: [AdviceInput]) async throws -> [Advice] {
        var out: [Advice] = []
        var start = 0
        while start < inputs.count {
            let chunk = Array(inputs[start..<min(start + batchSize, inputs.count)])
            out += try await request(chunk)
            start += batchSize
        }
        return out
    }

    func request(_ chunk: [AdviceInput]) async throws -> [Advice] {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": Self.system,
            "fallbacks": "default",
            "output_config": [
                "effort": "low",
                "format": ["type": "json_schema", "schema": Self.schema],
            ],
            "messages": [["role": "user", "content": try AdvisorPrompt.userMessage(chunk)]],
        ]
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw CleanerError.ai("HTTP \(status): \(String(data: data, encoding: .utf8)?.prefix(400) ?? "")")
        }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> [Advice] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CleanerError.ai(tr("ответ не JSON", "the answer is not JSON"))
        }
        let stop = obj["stop_reason"] as? String
        if stop == "refusal" { throw CleanerError.ai(tr("модель отказалась отвечать", "the model refused to answer")) }
        if stop == "max_tokens" { throw CleanerError.ai(tr("ответ обрезан (max_tokens)", "the answer was cut off (max_tokens)")) }
        let blocks = obj["content"] as? [[String: Any]] ?? []
        guard let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw CleanerError.ai(tr("в ответе нет текста", "no text in the answer"))
        }
        return try AdvisorPrompt.decode(text)
    }
}
