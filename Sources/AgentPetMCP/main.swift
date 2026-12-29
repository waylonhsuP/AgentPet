import Foundation

// MARK: - Logging (stderr only; stdout is reserved strictly for JSON-RPC 2.0 frames)

private func logStderr(_ message: String) {
    let line = "[AgentPetMCP] \(message)\n"
    if let data = line.data(using: .utf8) {
        try? FileHandle.standardError.write(contentsOf: data)
    }
}

private func writeStdoutJSON(_ object: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(object),
          var data = try? JSONSerialization.data(withJSONObject: object, options: []) else {
        logStderr("Failed to serialize JSON-RPC response")
        return
    }
    data.append(0x0A) // '\n'
    do {
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        logStderr("Failed to write stdout: \(error)")
    }
}

// MARK: - Argument Extraction Helpers

private func isJSONBool(_ value: Any) -> Bool {
    guard let num = value as? NSNumber else { return false }
    return CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID()
}

private func stringArg(_ args: [String: Any], _ key: String) -> String? {
    guard let val = args[key] as? String else { return nil }
    return val
}

private func intArg(_ args: [String: Any], _ key: String) -> Int? {
    guard let raw = args[key], !isJSONBool(raw) else { return nil }
    if let i = raw as? Int { return i }
    if let n = raw as? NSNumber { return n.intValue }
    return nil
}

private func doubleArg(_ args: [String: Any], _ key: String) -> Double? {
    guard let raw = args[key], !isJSONBool(raw) else { return nil }
    if let d = raw as? Double { return d }
    if let i = raw as? Int { return Double(i) }
    if let n = raw as? NSNumber { return n.doubleValue }
    return nil
}

private func boolArg(_ args: [String: Any], _ key: String) -> Bool? {
    guard let raw = args[key], isJSONBool(raw), let num = raw as? NSNumber else { return nil }
    return num.boolValue
}

private func intArrayArg(_ args: [String: Any], _ key: String) -> [Int]? {
    guard let rawArray = args[key] as? [Any] else { return nil }
    var out: [Int] = []
    out.reserveCapacity(rawArray.count)
    for item in rawArray {
        guard !isJSONBool(item) else { return nil }
        if let i = item as? Int {
            out.append(i)
        } else if let n = item as? NSNumber {
            out.append(n.intValue)
        } else {
            return nil
        }
    }
    return out
}

// MARK: - Local AgentPet HTTP Control Client

private final class AgentPetControlClient {
    let port: UInt16
    let tokenPath: String
    private let callerPid: Int32
    private let session: URLSession

    init() {
        let env = ProcessInfo.processInfo.environment
        self.port = env["AGENTPET_HTTP_PORT"].flatMap(UInt16.init) ?? 17890
        self.tokenPath = env["AGENTPET_CONTROL_TOKEN_PATH"]
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/agentpet/control.token")
                .path
        self.callerPid = ProcessInfo.processInfo.processIdentifier

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    struct CallOutcome {
        let isError: Bool
        let text: String
    }

    func request(
        method: String,
        path: String,
        body: [String: Any]? = nil,
        timeoutSeconds: TimeInterval = 20.0
    ) -> CallOutcome {
        guard let token = readControlToken() else {
            return CallOutcome(
                isError: true,
                text: "AgentPet control token not found at \(tokenPath). Please start AgentPet first so it creates the local control token."
            )
        }

        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            return CallOutcome(isError: true, text: "Invalid AgentPet URL path: \(path)")
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeoutSeconds
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("\(callerPid)", forHTTPHeaderField: "X-AgentPet-Caller-PID")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        if let body {
            guard JSONSerialization.isValidJSONObject(body),
                  let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
                return CallOutcome(isError: true, text: "Failed to encode request JSON body")
            }
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        final class Box: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }

        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            sem.signal()
        }
        task.resume()
        sem.wait()

        if let error = box.error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain,
               nsErr.code == NSURLErrorCannotConnectToHost
                || nsErr.code == NSURLErrorCannotFindHost
                || nsErr.code == NSURLErrorNetworkConnectionLost {
                return CallOutcome(
                    isError: true,
                    text: "Cannot connect to AgentPet at http://127.0.0.1:\(port). Please make sure the AgentPet app is running."
                )
            }
            return CallOutcome(
                isError: true,
                text: "HTTP request to AgentPet failed: \(error.localizedDescription)"
            )
        }

        guard let httpResp = box.response as? HTTPURLResponse else {
            return CallOutcome(isError: true, text: "Unexpected non-HTTP response from AgentPet")
        }

        let responseData = box.data ?? Data()
        let formattedBody = formatJSONOrText(responseData)

        if (200..<300).contains(httpResp.statusCode) {
            return CallOutcome(isError: false, text: formattedBody)
        }

        if httpResp.statusCode == 401 {
            return CallOutcome(
                isError: true,
                text: "AgentPet rejected authentication (HTTP 401). Token at \(tokenPath) may be stale—verify AgentPet is running. Details: \(formattedBody)"
            )
        }

        return CallOutcome(
            isError: true,
            text: "AgentPet returned HTTP \(httpResp.statusCode): \(formattedBody)"
        )
    }

    private func readControlToken() -> String? {
        guard let raw = try? String(contentsOfFile: tokenPath, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func formatJSONOrText(_ data: Data) -> String {
        guard !data.isEmpty else { return "{}" }
        if let obj = try? JSONSerialization.jsonObject(with: data, options: []),
           JSONSerialization.isValidJSONObject(obj),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            return str
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - MCP Server Implementation

private final class AgentPetMCPServer {
    private let client = AgentPetControlClient()
    private let supportedProtocolVersions: Set<String> = [
        "2024-11-05",
        "2025-03-26",
        "2025-06-18"
    ]

    func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            handleLine(trimmed)
        }
    }

    private func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let request = parsed as? [String: Any] else {
            sendError(id: NSNull(), code: -32700, message: "Parse error: invalid JSON")
            return
        }

        let hasId = request.keys.contains("id")
        let idValue: Any = request["id"] ?? NSNull()

        guard let method = request["method"] as? String, !method.isEmpty else {
            if hasId {
                sendError(id: idValue, code: -32600, message: "Invalid Request: missing method")
            }
            return
        }

        let params = (request["params"] as? [String: Any]) ?? [:]

        // JSON-RPC notifications have no "id" and must never receive a response.
        if !hasId {
            if method == "notifications/initialized" || method.hasPrefix("notifications/") {
                return
            }
            return
        }

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiatedVersion = (requestedVersion.map { supportedProtocolVersions.contains($0) } == true)
                ? requestedVersion!
                : "2024-11-05"
            let result: [String: Any] = [
                "protocolVersion": negotiatedVersion,
                "capabilities": [
                    "tools": [:] as [String: Any]
                ],
                "serverInfo": [
                    "name": "AgentPetMCP",
                    "version": "1.0.0"
                ]
            ]
            sendResult(id: idValue, result: result)

        case "ping":
            sendResult(id: idValue, result: [:])

        case "tools/list":
            sendResult(id: idValue, result: ["tools": Self.toolDefinitions])

        case "tools/call":
            handleToolCall(id: idValue, params: params)

        default:
            sendError(id: idValue, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func handleToolCall(id: Any, params: [String: Any]) {
        guard let name = params["name"] as? String, !name.isEmpty else {
            sendError(id: id, code: -32602, message: "Invalid params: missing tool name")
            return
        }
        let arguments = (params["arguments"] as? [String: Any]) ?? [:]
        let outcome: AgentPetControlClient.CallOutcome

        switch name {
        case "list_agents":
            outcome = client.request(method: "GET", path: "/agents")

        case "spawn_agent":
            guard let providerId = stringArg(arguments, "providerId"), !providerId.isEmpty else {
                sendToolResult(id: id, isError: true, text: "Missing required parameter: providerId (claude | codex | agy)")
                return
            }
            guard let directoryPath = stringArg(arguments, "directoryPath"), !directoryPath.isEmpty else {
                sendToolResult(id: id, isError: true, text: "Missing required parameter: directoryPath")
                return
            }
            var body: [String: Any] = [
                "providerId": providerId,
                "directoryPath": directoryPath
            ]
            if let model = stringArg(arguments, "model"), !model.isEmpty {
                body["model"] = model
            }
            if let initialPrompt = stringArg(arguments, "initialPrompt"), !initialPrompt.isEmpty {
                body["initialPrompt"] = initialPrompt
            }
            outcome = client.request(method: "POST", path: "/agents/spawn", body: body, timeoutSeconds: 30.0)

        case "send_to_agent":
            guard let pid = intArg(arguments, "pid"), pid > 1 else {
                sendToolResult(id: id, isError: true, text: "Missing or invalid required parameter: pid")
                return
            }
            guard let text = stringArg(arguments, "text"), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendToolResult(id: id, isError: true, text: "Missing or empty required parameter: text")
                return
            }
            outcome = client.request(
                method: "POST",
                path: "/agents/\(pid)/send",
                body: ["text": text],
                timeoutSeconds: 20.0
            )

        case "read_agent_output":
            guard let pid = intArg(arguments, "pid"), pid > 1 else {
                sendToolResult(id: id, isError: true, text: "Missing or invalid required parameter: pid")
                return
            }
            let limit = min(max(intArg(arguments, "limit") ?? 15, 1), 200)
            let includeScreen = boolArg(arguments, "includeScreen") ?? true
            let query = "limit=\(limit)&includeScreen=\(includeScreen ? "true" : "false")"
            outcome = client.request(method: "GET", path: "/agents/\(pid)/output?\(query)", timeoutSeconds: 20.0)

        case "wait_for_agents":
            guard let pids = intArrayArg(arguments, "pids"), !pids.isEmpty else {
                sendToolResult(id: id, isError: true, text: "Missing or empty required parameter: pids (array of integer PIDs)")
                return
            }
            let timeout = min(max(doubleArg(arguments, "timeoutSeconds") ?? 120.0, 5.0), 300.0)
            let mode = (stringArg(arguments, "mode") ?? "any").lowercased()
            guard mode == "any" || mode == "all" else {
                sendToolResult(id: id, isError: true, text: "Invalid parameter: mode must be \"any\" or \"all\"")
                return
            }
            let body: [String: Any] = [
                "pids": pids,
                "timeoutSeconds": timeout,
                "mode": mode
            ]
            outcome = client.request(
                method: "POST",
                path: "/agents/wait",
                body: body,
                timeoutSeconds: timeout + 15.0
            )

        case "stop_agent":
            guard let pid = intArg(arguments, "pid"), pid > 1 else {
                sendToolResult(id: id, isError: true, text: "Missing or invalid required parameter: pid")
                return
            }
            let force = boolArg(arguments, "force") ?? false
            let path = force ? "/agents/\(pid)?force=true" : "/agents/\(pid)"
            outcome = client.request(method: "DELETE", path: path, timeoutSeconds: 15.0)

        default:
            sendError(id: id, code: -32602, message: "Unknown tool: \(name)")
            return
        }

        sendToolResult(id: id, isError: outcome.isError, text: outcome.text)
    }

    private func sendResult(id: Any, result: [String: Any]) {
        writeStdoutJSON([
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ])
    }

    private func sendToolResult(id: Any, isError: Bool, text: String) {
        sendResult(id: id, result: [
            "content": [
                ["type": "text", "text": text]
            ],
            "isError": isError
        ])
    }

    private func sendError(id: Any, code: Int, message: String) {
        writeStdoutJSON([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }

    // MARK: - Tool Schemas

    private static let toolDefinitions: [[String: Any]] = [
        [
            "name": "list_agents",
            "description": "List all live AI CLI agents detected by AgentPet (claude, codex, agy), including PID, provider, working directory, state (working/waiting/waiting_approval/idle), statusDetail, isManagedPTY, isWaitingApproval, ownerPid (present for manager-spawned workers), and lastActivity.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false
            ]
        ],
        [
            "name": "spawn_agent",
            "description": "Spawn a new worker agent (claude, codex, or agy) inside AgentPet's built-in background PTY (max 6 concurrent workers per manager; manually launched agents are unlimited and do not count toward this quota). If initialPrompt is supplied, waits up to 8 seconds for the prompt to be ready and sends it; if the worker pauses on folder-trust or permission approval, returns state=waiting_approval without auto-approving so the human can approve in AgentPet's UI.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "providerId": [
                        "type": "string",
                        "enum": ["claude", "codex", "agy"],
                        "description": "Which CLI agent provider to launch."
                    ],
                    "directoryPath": [
                        "type": "string",
                        "description": "Absolute path to the project working directory for the worker agent."
                    ],
                    "model": [
                        "type": "string",
                        "description": "Optional model identifier override (e.g. sonnet, opus, gpt-5.4, pro)."
                    ],
                    "initialPrompt": [
                        "type": "string",
                        "description": "Optional initial task prompt sent once the worker PTY is ready for input."
                    ]
                ],
                "required": ["providerId", "directoryPath"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "send_to_agent",
            "description": "Send a text instruction to an active worker agent via its live terminal channel (prefers AgentPet managed PTY). Cannot send to the calling manager agent itself and refuses to bypass interactive approval prompts.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pid": [
                        "type": "integer",
                        "description": "PID of the target worker agent."
                    ],
                    "text": [
                        "type": "string",
                        "description": "Instruction or follow-up message to inject into the worker."
                    ]
                ],
                "required": ["pid", "text"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "read_agent_output",
            "description": "Read recent structured transcript messages (role, text, toolName, timestamp) and optional live PTY screen capture + parsed interactive prompt for a target agent.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pid": [
                        "type": "integer",
                        "description": "PID of the target agent."
                    ],
                    "limit": [
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 200,
                        "default": 15,
                        "description": "Maximum number of recent transcript messages to return (default 15)."
                    ],
                    "includeScreen": [
                        "type": "boolean",
                        "default": true,
                        "description": "Whether to attach the visible managed PTY screen and parsed interactive prompt (default true)."
                    ]
                ],
                "required": ["pid"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "wait_for_agents",
            "description": "Block efficiently on AgentPet's side until any or all target worker agents finish their turn (completed), require human approval/input (waiting_approval), exit (exited), or time out (timeout). Human-in-the-Loop: when waiting_approval is returned, inform the user to confirm in AgentPet's desktop UI instead of auto-approving.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pids": [
                        "type": "array",
                        "items": ["type": "integer"],
                        "minItems": 1,
                        "description": "List of target worker PIDs to monitor."
                    ],
                    "timeoutSeconds": [
                        "type": "number",
                        "minimum": 5,
                        "maximum": 300,
                        "default": 120,
                        "description": "Maximum seconds to wait (clamped to 5-300, default 120)."
                    ],
                    "mode": [
                        "type": "string",
                        "enum": ["any", "all"],
                        "default": "any",
                        "description": "Return as soon as 'any' target reaches a terminal state, or wait for 'all' targets."
                    ]
                ],
                "required": ["pids"],
                "additionalProperties": false
            ]
        ],
        [
            "name": "stop_agent",
            "description": "Terminate a background PTY worker agent spawned by this manager. Workers owned by other managers, manually launched sessions, and external terminal sessions are protected and return HTTP 403 Forbidden.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pid": [
                        "type": "integer",
                        "description": "PID of the AgentPet-managed worker to stop."
                    ],
                    "force": [
                        "type": "boolean",
                        "default": false,
                        "description": "If true, immediately send SIGKILL instead of SIGTERM."
                    ]
                ],
                "required": ["pid"],
                "additionalProperties": false
            ]
        ]
    ]
}

// MARK: - Entry Point

AgentPetMCPServer().run()
