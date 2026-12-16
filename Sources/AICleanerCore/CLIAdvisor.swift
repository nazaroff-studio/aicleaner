import Foundation

/// Which AI to ask. The CLI providers use the accounts already logged in on this Mac (no API key).
public struct AISettings: Codable, Sendable, Equatable {
    public enum Provider: String, Codable, Sendable, CaseIterable {
        /// Codex CLI (ChatGPT login): tries each account in `codexHomes` until one answers.
        case codex
        /// Claude Code CLI (Claude login): tries each profile in `claudeConfigDirs`.
        case claude
        /// Anthropic Messages API with a key from the Keychain / ANTHROPIC_API_KEY.
        case api

        public var title: String {
            switch self {
            case .codex: return "Codex CLI"
            case .claude: return "Claude Code CLI"
            case .api: return tr("Anthropic API (ключ)", "Anthropic API (key)")
            }
        }
    }

    public var provider: Provider = .codex
    /// CODEX_HOME folders, in the order they are tried (cx1, cx2).
    public var codexHomes: [String] = ["~/.codex"]
    /// CLAUDE_CONFIG_DIR folders, in the order they are tried.
    public var claudeConfigDirs: [String] = ["~/.claude"]
    /// Empty: the CLI's own default model.
    public var model: String = ""
    public var timeoutSeconds: Double = 300

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AISettings()
        provider = (try? c.decodeIfPresent(Provider.self, forKey: .provider)) ?? d.provider
        codexHomes = try c.decodeIfPresent([String].self, forKey: .codexHomes) ?? d.codexHomes
        claudeConfigDirs = try c.decodeIfPresent([String].self, forKey: .claudeConfigDirs) ?? d.claudeConfigDirs
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
    }
}

/// Asks the AI through a locally installed, already logged-in CLI (`codex exec` or `claude -p`),
/// with structured JSON output and no tools: the model only reads the metadata it is given.
/// Each account is tried in turn; the first that answers wins.
public final class CLIAdvisor: Advisor, @unchecked Sendable {
    public let settings: AISettings
    public var batchSize = 60
    /// "codex · ~/.codex" — which account answered last.
    public private(set) var lastUsed: String?
    /// Problems with accounts that were skipped before one answered.
    public private(set) var skipped: [String] = []
    /// Tests: run this executable instead of the installed CLI.
    var binaryOverride: String?

    public init(settings: AISettings) { self.settings = settings }

    public func advise(_ inputs: [AdviceInput]) async throws -> [Advice] {
        var out: [Advice] = []
        var start = 0
        while start < inputs.count {
            let chunk = Array(inputs[start..<min(start + batchSize, inputs.count)])
            out += try ask(AdvisorPrompt.userMessage(chunk))
            start += batchSize
        }
        return out
    }

    /// One batch of advice, every configured account in order.
    func ask(_ message: String) throws -> [Advice] {
        try AdvisorPrompt.decode(query(system: AdvisorPrompt.system, schemaJSON: AdvisorPrompt.schemaJSON(), message: message))
    }

    /// Any question with a JSON-schema answer: the JSON text of the first account that answers.
    public func query(system: String, schemaJSON: String, message: String) throws -> String {
        let accounts: [String]
        switch settings.provider {
        case .codex: accounts = settings.codexHomes
        case .claude: accounts = settings.claudeConfigDirs
        case .api: throw CleanerError.ai(tr("для API используйте ClaudeAdvisor", "use ClaudeAdvisor for the API"))
        }
        guard !accounts.isEmpty else { throw CleanerError.ai(tr("не указан ни один аккаунт \(settings.provider.rawValue)", "no \(settings.provider.rawValue) account set")) }
        var errors: [String] = []
        for account in accounts {
            let dir = (account as NSString).expandingTildeInPath
            do {
                let text = try settings.provider == .codex
                    ? askCodex(system: system, schemaJSON: schemaJSON, message: message, home: dir)
                    : askClaude(system: system, schemaJSON: schemaJSON, message: message, configDir: dir)
                lastUsed = "\(settings.provider.rawValue) · \(account)"
                skipped = errors
                return text
            } catch {
                errors.append("\(account): \(error)")
            }
        }
        skipped = errors
        throw CleanerError.ai(tr("ни один аккаунт не ответил — ", "no account answered — ") + errors.joined(separator: "; "))
    }

    // MARK: Codex

    func askCodex(system: String, schemaJSON: String, message: String, home: String) throws -> String {
        guard let bin = binaryOverride ?? Self.locate("codex") else { throw CleanerError.ai(tr("codex не найден (brew install codex)", "codex not found (brew install codex)")) }
        let work = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        let schema = work.appendingPathComponent("schema.json")
        let answer = work.appendingPathComponent("answer.json")
        try Data(schemaJSON.utf8).write(to: schema)
        var args = ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral",
                    "--output-schema", schema.path, "-o", answer.path, "-C", work.path]
        if !settings.model.isEmpty { args += ["-m", settings.model] }
        args.append("-")  // prompt from stdin: names never appear in the process list
        let prompt = system + "\n\nОтветь только JSON по схеме.\n\n" + message
        var env = Self.baseEnvironment()
        env["CODEX_HOME"] = home
        let r = try Self.run(bin, args, stdin: prompt, env: env, cwd: work, timeout: settings.timeoutSeconds)
        guard r.status == 0, let text = try? String(contentsOf: answer, encoding: .utf8), !text.isEmpty else {
            throw CleanerError.ai(tr("codex: код \(r.status): \(Self.tail(r.err.isEmpty ? r.out : r.err))", "codex: exit code \(r.status): \(Self.tail(r.err.isEmpty ? r.out : r.err))"))
        }
        return text
    }

    // MARK: Claude Code

    func askClaude(system: String, schemaJSON: String, message: String, configDir: String) throws -> String {
        guard let bin = binaryOverride ?? Self.locate("claude") else { throw CleanerError.ai(tr("claude не найден", "claude not found")) }
        let work = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: work) }
        var args = ["-p", "--output-format", "json", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
                    "--no-session-persistence", "--system-prompt", system, "--json-schema", schemaJSON]
        if !settings.model.isEmpty { args += ["--model", settings.model] }
        var env = Self.baseEnvironment()
        env["CLAUDE_CONFIG_DIR"] = configDir
        env.removeValue(forKey: "ANTHROPIC_API_KEY")  // the subscription login, never a paid key
        let r = try Self.run(bin, args, stdin: message, env: env, cwd: work, timeout: settings.timeoutSeconds)
        return try Self.claudeJSON(r.out, status: r.status, err: r.err)
    }

    static func parseClaude(_ out: String, status: Int32, err: String) throws -> [Advice] {
        try AdvisorPrompt.decode(claudeJSON(out, status: status, err: err))
    }

    /// `claude -p --output-format json` result: structured_output when --json-schema worked, else the text.
    static func claudeJSON(_ out: String, status: Int32, err: String) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] else {
            throw CleanerError.ai(tr("claude: код \(status): \(tail(err.isEmpty ? out : err))", "claude: exit code \(status): \(tail(err.isEmpty ? out : err))"))
        }
        if obj["is_error"] as? Bool == true {
            throw CleanerError.ai("claude: \(tail(obj["result"] as? String ?? tr("ошибка", "error")))")
        }
        if let so = obj["structured_output"], JSONSerialization.isValidJSONObject(so) {
            return String(data: try JSONSerialization.data(withJSONObject: so), encoding: .utf8)!
        }
        guard let text = obj["result"] as? String else { throw CleanerError.ai(tr("claude: в ответе нет результата", "claude: no result in the answer")) }
        return text
    }

    // MARK: process plumbing

    /// The app started from Finder has a bare PATH: look in the usual install places too.
    static func locate(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/.bun/bin"]
        for d in dirs {
            let p = (d as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin"]
        env["PATH"] = ((env["PATH"].map { [$0] } ?? []) + extra).joined(separator: ":")
        env["NO_COLOR"] = "1"
        return env
    }

    static func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("aicleaner-ai-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func tail(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 300 ? "…" + t.suffix(300) : t
    }

    struct Result { let status: Int32; let out: String; let err: String }

    /// Runs `bin` with stdin, collects both outputs, kills it after `timeout` seconds.
    static func run(_ bin: String, _ args: [String], stdin: String, env: [String: String], cwd: URL, timeout: Double) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.environment = env
        p.currentDirectoryURL = cwd
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let lock = NSLock()
        var out = Data(), err = Data()
        outPipe.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; lock.lock(); out += d; lock.unlock() }
        errPipe.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; lock.lock(); err += d; lock.unlock() }
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        inPipe.fileHandleForWriting.write(Data(stdin.utf8))
        try? inPipe.fileHandleForWriting.close()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 5)
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw CleanerError.ai(tr("\((bin as NSString).lastPathComponent) не ответил за \(Int(timeout)) с", "\((bin as NSString).lastPathComponent) did not answer in \(Int(timeout)) s"))
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        out += outPipe.fileHandleForReading.readDataToEndOfFile()
        err += errPipe.fileHandleForReading.readDataToEndOfFile()
        lock.unlock()
        return Result(status: p.terminationStatus, out: String(decoding: out, as: UTF8.self), err: String(decoding: err, as: UTF8.self))
    }
}
