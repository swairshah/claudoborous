#!/usr/bin/env swift
/// nanocode - minimal claude code alternative (Swift implementation)

import Foundation

let API_URL = "https://api.anthropic.com/v1/messages"
let MODEL = "claude-opus-4-5"

// ANSI colors
let RESET = "\u{001B}[0m"
let BOLD = "\u{001B}[1m"
let DIM = "\u{001B}[2m"
let BLUE = "\u{001B}[34m"
let CYAN = "\u{001B}[36m"
let GREEN = "\u{001B}[32m"
let YELLOW = "\u{001B}[33m"
let RED = "\u{001B}[31m"

// MARK: - Tool Implementations

func toolRead(_ args: [String: Any]) -> String {
    guard let path = args["path"] as? String else { return "error: path required" }
    do {
        let content = try String(contentsOfFile: path, encoding: .utf8)
        let lines = content.components(separatedBy: "\n")
        let offset = args["offset"] as? Int ?? 0
        let limit = args["limit"] as? Int ?? lines.count
        let selected = Array(lines.dropFirst(offset).prefix(limit))
        return selected.enumerated().map { idx, line in
            String(format: "%4d| %@", offset + idx + 1, line)
        }.joined(separator: "\n")
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

func toolWrite(_ args: [String: Any]) -> String {
    guard let path = args["path"] as? String,
          let content = args["content"] as? String else { return "error: path and content required" }
    do {
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        return "ok"
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

func toolEdit(_ args: [String: Any]) -> String {
    guard let path = args["path"] as? String,
          let old = args["old"] as? String,
          let new = args["new"] as? String else { return "error: path, old, and new required" }
    do {
        var text = try String(contentsOfFile: path, encoding: .utf8)
        guard text.contains(old) else { return "error: old_string not found" }
        
        let count = text.components(separatedBy: old).count - 1
        let replaceAll = args["all"] as? Bool ?? false
        
        if !replaceAll && count > 1 {
            return "error: old_string appears \(count) times, must be unique (use all=true)"
        }
        
        if replaceAll {
            text = text.replacingOccurrences(of: old, with: new)
        } else {
            if let range = text.range(of: old) {
                text = text.replacingCharacters(in: range, with: new)
            }
        }
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        return "ok"
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

func toolGlob(_ args: [String: Any]) -> String {
    guard let pat = args["pat"] as? String else { return "error: pat required" }
    let basePath = args["path"] as? String ?? "."
    let pattern = (basePath + "/" + pat).replacingOccurrences(of: "//", with: "/")
    
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = ["-c", "find \(basePath) -path '\(pattern)' 2>/dev/null | head -100"]
    
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    
    do {
        try task.run()
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        var output = String(data: data, encoding: .utf8) ?? ""
        output = output.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if output.isEmpty {
            return "none"
        }
        
        // Sort by mtime
        var files = output.components(separatedBy: "\n")
        files.sort { f1, f2 in
            let fm = FileManager.default
            let m1 = (try? fm.attributesOfItem(atPath: f1)[.modificationDate] as? Date) ?? Date.distantPast
            let m2 = (try? fm.attributesOfItem(atPath: f2)[.modificationDate] as? Date) ?? Date.distantPast
            return m1 > m2
        }
        return files.joined(separator: "\n")
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

func toolGrep(_ args: [String: Any]) -> String {
    guard let pat = args["pat"] as? String else { return "error: pat required" }
    let basePath = args["path"] as? String ?? "."
    
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
    task.arguments = ["-rn", "-E", pat, basePath]
    
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    
    do {
        try task.run()
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        var output = String(data: data, encoding: .utf8) ?? ""
        output = output.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if output.isEmpty { return "none" }
        
        let lines = output.components(separatedBy: "\n")
        return lines.prefix(50).joined(separator: "\n")
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

func toolBash(_ args: [String: Any]) -> String {
    guard let cmd = args["cmd"] as? String else { return "error: cmd required" }
    
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = ["-c", cmd]
    
    let outPipe = Pipe()
    let errPipe = Pipe()
    task.standardOutput = outPipe
    task.standardError = errPipe
    
    do {
        try task.run()
        task.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let output = (String(data: outData, encoding: .utf8) ?? "") + (String(data: errData, encoding: .utf8) ?? "")
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(empty)" : trimmed
    } catch {
        return "error: \(error.localizedDescription)"
    }
}

// MARK: - Tool Registry

struct ToolDef {
    let description: String
    let params: [(String, String, Bool)] // (name, type, required)
    let fn: ([String: Any]) -> String
}

let TOOLS: [String: ToolDef] = [
    "read": ToolDef(
        description: "Read file with line numbers (file path, not directory)",
        params: [("path", "string", true), ("offset", "integer", false), ("limit", "integer", false)],
        fn: toolRead
    ),
    "write": ToolDef(
        description: "Write content to file",
        params: [("path", "string", true), ("content", "string", true)],
        fn: toolWrite
    ),
    "edit": ToolDef(
        description: "Replace old with new in file (old must be unique unless all=true)",
        params: [("path", "string", true), ("old", "string", true), ("new", "string", true), ("all", "boolean", false)],
        fn: toolEdit
    ),
    "glob": ToolDef(
        description: "Find files by pattern, sorted by mtime",
        params: [("pat", "string", true), ("path", "string", false)],
        fn: toolGlob
    ),
    "grep": ToolDef(
        description: "Search files for regex pattern",
        params: [("pat", "string", true), ("path", "string", false)],
        fn: toolGrep
    ),
    "bash": ToolDef(
        description: "Run shell command",
        params: [("cmd", "string", true)],
        fn: toolBash
    )
]

func runTool(_ name: String, _ args: [String: Any]) -> String {
    guard let tool = TOOLS[name] else { return "error: unknown tool \(name)" }
    return tool.fn(args)
}

func makeSchema() -> [[String: Any]] {
    var result: [[String: Any]] = []
    for (name, tool) in TOOLS {
        var properties: [String: Any] = [:]
        var required: [String] = []
        for (paramName, paramType, isRequired) in tool.params {
            properties[paramName] = ["type": paramType]
            if isRequired { required.append(paramName) }
        }
        result.append([
            "name": name,
            "description": tool.description,
            "input_schema": [
                "type": "object",
                "properties": properties,
                "required": required
            ]
        ])
    }
    return result
}

// MARK: - API

func callAPI(_ messages: [[String: Any]], _ systemPrompt: String) throws -> [String: Any] {
    guard let apiKey = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] else {
        throw NSError(domain: "nanocode", code: 1, userInfo: [NSLocalizedDescriptionKey: "ANTHROPIC_API_KEY not set"])
    }
    
    let body: [String: Any] = [
        "model": MODEL,
        "max_tokens": 8192,
        "system": systemPrompt,
        "messages": messages,
        "tools": makeSchema()
    ]
    
    let jsonData = try JSONSerialization.data(withJSONObject: body)
    
    var request = URLRequest(url: URL(string: API_URL)!)
    request.httpMethod = "POST"
    request.httpBody = jsonData
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    
    let semaphore = DispatchSemaphore(value: 0)
    var responseData: Data?
    var responseError: Error?
    
    let task = URLSession.shared.dataTask(with: request) { data, response, error in
        responseData = data
        responseError = error
        semaphore.signal()
    }
    task.resume()
    semaphore.wait()
    
    if let error = responseError { throw error }
    guard let data = responseData else {
        throw NSError(domain: "nanocode", code: 2, userInfo: [NSLocalizedDescriptionKey: "No response data"])
    }
    
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NSError(domain: "nanocode", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
    }
    
    return json
}

// MARK: - UI

func separator() -> String {
    var cols = 80
    var ws = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 {
        cols = min(Int(ws.ws_col), 80)
    }
    return "\(DIM)\(String(repeating: "─", count: cols))\(RESET)"
}

func renderMarkdown(_ text: String) -> String {
    var result = text
    let pattern = #"\*\*(.+?)\*\*"#
    if let regex = try? NSRegularExpression(pattern: pattern) {
        let range = NSRange(text.startIndex..., in: text)
        result = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "\(BOLD)$1\(RESET)")
    }
    return result
}

// MARK: - Main

func main() {
    let cwd = FileManager.default.currentDirectoryPath
    print("\(BOLD)nanocode\(RESET) | \(DIM)\(MODEL) | \(cwd)\(RESET)\n")
    
    var messages: [[String: Any]] = []
    let systemPrompt = "Concise coding assistant. cwd: \(cwd)"
    
    while true {
        print(separator())
        print("\(BOLD)\(BLUE)❯\(RESET) ", terminator: "")
        fflush(stdout)
        
        guard let userInput = readLine()?.trimmingCharacters(in: .whitespaces), !userInput.isEmpty else {
            continue
        }
        
        print(separator())
        
        if userInput == "/q" || userInput == "exit" { break }
        if userInput == "/c" {
            messages = []
            print("\(GREEN)⏺ Cleared conversation\(RESET)")
            continue
        }
        
        messages.append(["role": "user", "content": userInput])
        
        // Agentic loop
        agenticLoop: while true {
            do {
                let response = try callAPI(messages, systemPrompt)
                guard let contentBlocks = response["content"] as? [[String: Any]] else { break }
                
                var toolResults: [[String: Any]] = []
                
                for block in contentBlocks {
                    guard let blockType = block["type"] as? String else { continue }
                    
                    if blockType == "text", let text = block["text"] as? String {
                        print("\n\(CYAN)⏺\(RESET) \(renderMarkdown(text))")
                    }
                    
                    if blockType == "tool_use" {
                        guard let toolName = block["name"] as? String,
                              let toolArgs = block["input"] as? [String: Any],
                              let toolId = block["id"] as? String else { continue }
                        
                        let firstArg = toolArgs.values.first.map { "\($0)" } ?? ""
                        let argPreview = String(firstArg.prefix(50))
                        print("\n\(GREEN)⏺ \(toolName.capitalized)\(RESET)(\(DIM)\(argPreview)\(RESET))")
                        
                        let result = runTool(toolName, toolArgs)
                        let resultLines = result.components(separatedBy: "\n")
                        var preview = String(resultLines[0].prefix(60))
                        if resultLines.count > 1 {
                            preview += " ... +\(resultLines.count - 1) lines"
                        } else if resultLines[0].count > 60 {
                            preview += "..."
                        }
                        print("  \(DIM)⎿  \(preview)\(RESET)")
                        
                        toolResults.append([
                            "type": "tool_result",
                            "tool_use_id": toolId,
                            "content": result
                        ])
                    }
                }
                
                messages.append(["role": "assistant", "content": contentBlocks])
                
                if toolResults.isEmpty { break agenticLoop }
                messages.append(["role": "user", "content": toolResults])
                
            } catch {
                print("\(RED)⏺ Error: \(error.localizedDescription)\(RESET)")
                break agenticLoop
            }
        }
        
        print()
    }
}

main()
