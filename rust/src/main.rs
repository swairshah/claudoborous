//! nanocode - minimal claude code alternative

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::env;
use std::fs;
use std::io::{BufRead, BufReader};
use std::process::Command;
use std::time::SystemTime;

const API_URL: &str = "https://api.anthropic.com/v1/messages";
const MODEL: &str = "claude-opus-4-5";

// ANSI colors
const RESET: &str = "\x1b[0m";
const BOLD: &str = "\x1b[1m";
const DIM: &str = "\x1b[2m";
const BLUE: &str = "\x1b[34m";
const CYAN: &str = "\x1b[36m";
const GREEN: &str = "\x1b[32m";
const RED: &str = "\x1b[31m";

// --- Tool implementations ---

fn tool_read(args: &Value) -> String {
    let path = args["path"].as_str().unwrap_or("");
    let content = match fs::read_to_string(path) {
        Ok(c) => c,
        Err(e) => return format!("error: {e}"),
    };

    let lines: Vec<&str> = content.lines().collect();
    let offset = args["offset"].as_u64().unwrap_or(0) as usize;
    let limit = args["limit"].as_u64().unwrap_or(lines.len() as u64) as usize;

    lines
        .iter()
        .skip(offset)
        .take(limit)
        .enumerate()
        .map(|(idx, line)| format!("{:4}| {}", offset + idx + 1, line))
        .collect::<Vec<_>>()
        .join("\n")
}

fn tool_write(args: &Value) -> String {
    let path = args["path"].as_str().unwrap_or("");
    let content = args["content"].as_str().unwrap_or("");

    match fs::write(path, content) {
        Ok(_) => "ok".to_string(),
        Err(e) => format!("error: {e}"),
    }
}

fn tool_edit(args: &Value) -> String {
    let path = args["path"].as_str().unwrap_or("");
    let old = args["old"].as_str().unwrap_or("");
    let new = args["new"].as_str().unwrap_or("");
    let replace_all = args["all"].as_bool().unwrap_or(false);

    let text = match fs::read_to_string(path) {
        Ok(c) => c,
        Err(e) => return format!("error: {e}"),
    };

    if !text.contains(old) {
        return "error: old_string not found".to_string();
    }

    let count = text.matches(old).count();
    if !replace_all && count > 1 {
        return format!("error: old_string appears {count} times, must be unique (use all=true)");
    }

    let replacement = if replace_all {
        text.replace(old, new)
    } else {
        text.replacen(old, new, 1)
    };

    match fs::write(path, replacement) {
        Ok(_) => "ok".to_string(),
        Err(e) => format!("error: {e}"),
    }
}

fn tool_glob(args: &Value) -> String {
    let base_path = args["path"].as_str().unwrap_or(".");
    let pattern = args["pat"].as_str().unwrap_or("");
    let full_pattern = format!("{base_path}/{pattern}").replace("//", "/");

    let mut files: Vec<(String, SystemTime)> = glob::glob(&full_pattern)
        .map(|paths| {
            paths
                .filter_map(Result::ok)
                .filter_map(|p| {
                    let path_str = p.display().to_string();
                    let mtime = p.metadata().ok()?.modified().ok()?;
                    Some((path_str, mtime))
                })
                .collect()
        })
        .unwrap_or_default();

    files.sort_by(|a, b| b.1.cmp(&a.1));

    let result: Vec<String> = files.into_iter().map(|(p, _)| p).collect();
    if result.is_empty() {
        "none".to_string()
    } else {
        result.join("\n")
    }
}

fn tool_grep(args: &Value) -> String {
    let pattern = args["pat"].as_str().unwrap_or("");
    let base_path = args["path"].as_str().unwrap_or(".");

    let re = match regex::Regex::new(pattern) {
        Ok(r) => r,
        Err(e) => return format!("error: invalid regex: {e}"),
    };

    let glob_pattern = format!("{base_path}/**/*");
    let mut hits = Vec::new();

    if let Ok(paths) = glob::glob(&glob_pattern) {
        for entry in paths.filter_map(Result::ok) {
            if !entry.is_file() {
                continue;
            }

            let file = match fs::File::open(&entry) {
                Ok(f) => f,
                Err(_) => continue,
            };

            let reader = BufReader::new(file);
            for (line_num, line) in reader.lines().enumerate() {
                if let Ok(line_content) = line {
                    if re.is_match(&line_content) {
                        hits.push(format!(
                            "{}:{}:{}",
                            entry.display(),
                            line_num + 1,
                            line_content
                        ));
                        if hits.len() >= 50 {
                            break;
                        }
                    }
                }
            }
            if hits.len() >= 50 {
                break;
            }
        }
    }

    if hits.is_empty() {
        "none".to_string()
    } else {
        hits.join("\n")
    }
}

fn tool_bash(args: &Value) -> String {
    let cmd = args["cmd"].as_str().unwrap_or("");

    let output = Command::new("sh").arg("-c").arg(cmd).output();

    match output {
        Ok(out) => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            let stderr = String::from_utf8_lossy(&out.stderr);
            let result = format!("{stdout}{stderr}").trim().to_string();
            if result.is_empty() {
                "(empty)".to_string()
            } else {
                result
            }
        }
        Err(e) => format!("error: {e}"),
    }
}

fn run_tool(name: &str, args: &Value) -> String {
    match name {
        "read" => tool_read(args),
        "write" => tool_write(args),
        "edit" => tool_edit(args),
        "glob" => tool_glob(args),
        "grep" => tool_grep(args),
        "bash" => tool_bash(args),
        _ => format!("error: unknown tool {name}"),
    }
}

// --- API types and schema ---

#[derive(Debug, Serialize, Deserialize)]
struct Message {
    role: String,
    content: Value,
}

#[derive(Debug, Deserialize)]
struct ApiResponse {
    content: Vec<ContentBlock>,
}

#[derive(Debug, Deserialize)]
struct ContentBlock {
    #[serde(rename = "type")]
    block_type: String,
    text: Option<String>,
    id: Option<String>,
    name: Option<String>,
    input: Option<Value>,
}

fn make_schema() -> Value {
    json!([
        {
            "name": "read",
            "description": "Read file with line numbers (file path, not directory)",
            "input_schema": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "offset": {"type": "integer"},
                    "limit": {"type": "integer"}
                },
                "required": ["path"]
            }
        },
        {
            "name": "write",
            "description": "Write content to file",
            "input_schema": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "content": {"type": "string"}
                },
                "required": ["path", "content"]
            }
        },
        {
            "name": "edit",
            "description": "Replace old with new in file (old must be unique unless all=true)",
            "input_schema": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old": {"type": "string"},
                    "new": {"type": "string"},
                    "all": {"type": "boolean"}
                },
                "required": ["path", "old", "new"]
            }
        },
        {
            "name": "glob",
            "description": "Find files by pattern, sorted by mtime",
            "input_schema": {
                "type": "object",
                "properties": {
                    "pat": {"type": "string"},
                    "path": {"type": "string"}
                },
                "required": ["pat"]
            }
        },
        {
            "name": "grep",
            "description": "Search files for regex pattern",
            "input_schema": {
                "type": "object",
                "properties": {
                    "pat": {"type": "string"},
                    "path": {"type": "string"}
                },
                "required": ["pat"]
            }
        },
        {
            "name": "bash",
            "description": "Run shell command",
            "input_schema": {
                "type": "object",
                "properties": {
                    "cmd": {"type": "string"}
                },
                "required": ["cmd"]
            }
        }
    ])
}

fn call_api(messages: &[Message], system_prompt: &str) -> Result<ApiResponse, String> {
    let api_key = env::var("ANTHROPIC_API_KEY").map_err(|_| "ANTHROPIC_API_KEY not set")?;

    let body = json!({
        "model": MODEL,
        "max_tokens": 8192,
        "system": system_prompt,
        "messages": messages,
        "tools": make_schema()
    });

    let response = ureq::post(API_URL)
        .set("Content-Type", "application/json")
        .set("x-api-key", &api_key)
        .set("anthropic-version", "2023-06-01")
        .send_json(&body)
        .map_err(|e| format!("API request failed: {e}"))?;

    response
        .into_json::<ApiResponse>()
        .map_err(|e| format!("Failed to parse response: {e}"))
}

fn separator() -> String {
    let width = termsize::get().map(|s| s.cols as usize).unwrap_or(80).min(80);
    format!("{DIM}{}{RESET}", "─".repeat(width))
}

fn render_markdown(text: &str) -> String {
    let re = regex::Regex::new(r"\*\*(.+?)\*\*").unwrap();
    re.replace_all(text, format!("{BOLD}$1{RESET}").as_str())
        .to_string()
}

fn main() {
    let cwd = env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| ".".to_string());

    println!("{BOLD}nanocode{RESET} | {DIM}{MODEL} | {cwd}{RESET}\n");

    let system_prompt = format!("Concise coding assistant. cwd: {cwd}");
    let mut messages: Vec<Message> = Vec::new();

    let mut rl = rustyline::DefaultEditor::new().expect("Failed to create editor");

    loop {
        println!("{}", separator());

        let readline = rl.readline(&format!("{BOLD}{BLUE}❯{RESET} "));
        let user_input = match readline {
            Ok(line) => line.trim().to_string(),
            Err(_) => break,
        };

        println!("{}", separator());

        if user_input.is_empty() {
            continue;
        }

        match user_input.as_str() {
            "/q" | "exit" => break,
            "/c" => {
                messages.clear();
                println!("{GREEN}⏺ Cleared conversation{RESET}");
                continue;
            }
            _ => {}
        }

        messages.push(Message {
            role: "user".to_string(),
            content: json!(user_input),
        });

        // Agentic loop: keep calling API until no more tool calls
        loop {
            let response = match call_api(&messages, &system_prompt) {
                Ok(r) => r,
                Err(e) => {
                    println!("{RED}⏺ Error: {e}{RESET}");
                    break;
                }
            };

            let mut tool_results: Vec<Value> = Vec::new();
            let mut content_blocks: Vec<Value> = Vec::new();

            for block in &response.content {
                match block.block_type.as_str() {
                    "text" => {
                        if let Some(text) = &block.text {
                            println!("\n{CYAN}⏺{RESET} {}", render_markdown(text));
                        }
                        content_blocks.push(json!({
                            "type": "text",
                            "text": block.text
                        }));
                    }
                    "tool_use" => {
                        let tool_name = block.name.as_deref().unwrap_or("");
                        let empty_obj = json!({});
                        let tool_args = block.input.as_ref().unwrap_or(&empty_obj);
                        let tool_id = block.id.as_deref().unwrap_or("");

                        let arg_preview: String = tool_args
                            .as_object()
                            .and_then(|obj| obj.values().next())
                            .and_then(|v| v.as_str())
                            .map(|s| s.chars().take(50).collect())
                            .unwrap_or_default();

                        let capitalized_name = tool_name
                            .chars()
                            .enumerate()
                            .map(|(i, c)| if i == 0 { c.to_ascii_uppercase() } else { c })
                            .collect::<String>();

                        println!("\n{GREEN}⏺ {capitalized_name}{RESET}({DIM}{arg_preview}{RESET})");

                        let result = run_tool(tool_name, tool_args);
                        let result_lines: Vec<&str> = result.lines().collect();
                        let mut preview: String = result_lines
                            .first()
                            .unwrap_or(&"")
                            .chars()
                            .take(60)
                            .collect();

                        if result_lines.len() > 1 {
                            preview.push_str(&format!(" ... +{} lines", result_lines.len() - 1));
                        } else if result_lines.first().map(|l| l.len()).unwrap_or(0) > 60 {
                            preview.push_str("...");
                        }

                        println!("  {DIM}⎿  {preview}{RESET}");

                        content_blocks.push(json!({
                            "type": "tool_use",
                            "id": tool_id,
                            "name": tool_name,
                            "input": tool_args
                        }));

                        tool_results.push(json!({
                            "type": "tool_result",
                            "tool_use_id": tool_id,
                            "content": result
                        }));
                    }
                    _ => {}
                }
            }

            messages.push(Message {
                role: "assistant".to_string(),
                content: json!(content_blocks),
            });

            if tool_results.is_empty() {
                break;
            }

            messages.push(Message {
                role: "user".to_string(),
                content: json!(tool_results),
            });
        }

        println!();
    }
}
