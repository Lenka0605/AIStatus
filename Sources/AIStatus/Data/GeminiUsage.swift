import Foundation

enum GeminiUsageClient {
    private static let minimumVersion = "1.5.22"
    private static let timeout: TimeInterval = 40

    private enum QueryError: LocalizedError {
        case unsupportedVersion

        var errorDescription: String? {
            L("请将 Antigravity 更新到 \(minimumVersion) 或更新版本")
        }
    }

    private struct UsageResponse: Decodable {
        struct Command: Decodable {
            struct Usage: Decodable {
                struct Group: Decodable {
                    struct Bucket: Decodable {
                        let id: String
                        let remainingFraction: Double?
                        let resetTime: String?
                    }
                    let buckets: [Bucket]
                }
                let groups: [Group]
            }
            let name: String
            let data: Usage
        }
        let status: String
        let command: Command
    }

    static func fetch(agy: URL? = locate()) async throws -> ProviderQuota {
        guard let agy else {
            throw FetchError.noCredentials(L("本机未安装 Antigravity，安装并登录后自动显示"))
        }
        let version = try await run(agy, ["--version"])
        let installedVersion = String(decoding: version.output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingPrefix("v")
        guard version.status == 0, installedVersion.first?.isNumber == true,
              installedVersion.compare(minimumVersion, options: .numeric) != .orderedAscending else {
            throw QueryError.unsupportedVersion
        }

        // 独立子命令在登录失效时直接退出。打印模式和交互模式都可能发起浏览器登录。
        let result = try await run(agy, ["--log-file", "/dev/null", "usage", "--json"])
        guard result.status == 0 else {
            if result.error.localizedCaseInsensitiveContains("please sign in") {
                throw FetchError.noCredentials(L("请在终端打开 Antigravity 登录，额度会自动恢复"))
            }
            throw FetchError.badResponse
        }
        return try parse(result.output)
    }

    /// 个人订阅的月费（美元）
    static func monthlyPrice(_ plan: String) -> Int? {
        ["Google AI Plus": 8, "Google AI Pro": 20, "Google AI Ultra": 250][plan]
    }

    /// agy 的安装位置：官方安装脚本放在 ~/.local/bin，也可能被装进 Homebrew 或 PATH 里
    private static func locate() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/agy", "\(home)/.antigravity-cli/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/agy" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private static func run(_ agy: URL, _ arguments: [String]) async throws -> (status: Int32, output: Data, error: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    // 分开读取 JSON 和错误信息，避免子进程因填满管道而卡住。
                    let files = FileManager.default
                    let dir = files.temporaryDirectory.appendingPathComponent("aistatus-agy-\(UUID().uuidString)")
                    try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    defer { try? files.removeItem(at: dir) }

                    let outputURL = dir.appendingPathComponent("output")
                    let errorURL = dir.appendingPathComponent("error")
                    try Data().write(to: outputURL)
                    try Data().write(to: errorURL)
                    let output = try FileHandle(forWritingTo: outputURL)
                    defer { try? output.close() }
                    let error = try FileHandle(forWritingTo: errorURL)
                    defer { try? error.close() }

                    let process = Process()
                    process.executableURL = agy
                    process.arguments = arguments
                    process.currentDirectoryURL = dir
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = output
                    process.standardError = error
                    try process.run()
                    let killer = DispatchWorkItem {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                    process.waitUntilExit()
                    killer.cancel()

                    return (process.terminationStatus, try Data(contentsOf: outputURL),
                            String(decoding: try Data(contentsOf: errorURL), as: UTF8.self))
                })
            }
        }
    }

    private static func parse(_ output: Data) throws -> ProviderQuota {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(UsageResponse.self, from: output),
              response.status == "SUCCESS", response.command.name == "usage" else {
            throw FetchError.badResponse
        }

        let buckets = response.command.data.groups.flatMap(\.buckets)
        var windows: [QuotaWindow] = []
        for (bucketID, windowID, isGemini, fiveHour) in [
            ("gemini-weekly", "gemini_weekly", true, false),
            ("gemini-5h", "gemini_5h", true, true),
            ("3p-weekly", "partner_weekly", false, false),
            ("3p-5h", "partner_5h", false, true),
        ] {
            guard let bucket = buckets.first(where: { $0.id == bucketID }),
                  let remaining = bucket.remainingFraction, (0...1).contains(remaining) else { continue }
            let resets = bucket.resetTime.flatMap(DateParsing.iso8601)
                .flatMap { $0 > Date(timeIntervalSince1970: 86_400 * 365) ? $0 : nil }
            // 没有重置时间、额度全满的 Claude/GPT 分组还没用过。
            if !isGemini && remaining == 1 && resets == nil { continue }
            let group = isGemini ? "Gemini" : L("Claude 和 GPT")
            windows.append(QuotaWindow(
                id: windowID,
                name: fiveHour ? .fiveHourOf(group) : .weeklyModel(group),
                usedPercent: (1 - remaining) * 100,
                resetsAt: resets,
                weekly: isGemini && !fiveHour))
        }
        guard !windows.isEmpty else { throw FetchError.badResponse }

        // 独立用量命令只提供额度。旧套餐和点数不能当作本次查询结果。
        return ProviderQuota(plan: nil, windows: windows, credits: nil, source: .live, asOf: Date())
    }
}
