#!/usr/bin/env bun
/**
 * nanocode - minimal claude code alternative
 */

import { readFileSync, writeFileSync, statSync } from "fs";
import { execSync } from "child_process";
import { createInterface } from "readline";
import { globSync } from "glob";

const API_URL = "https://api.anthropic.com/v1/messages";
const MODEL = "claude-opus-4-5";

// ANSI colors
const RESET = "\x1b[0m";
const BOLD = "\x1b[1m";
const DIM = "\x1b[2m";
const BLUE = "\x1b[34m";
const CYAN = "\x1b[36m";
const GREEN = "\x1b[32m";
const RED = "\x1b[31m";

// --- Tool implementations ---

interface ToolArgs {
  path?: string;
  content?: string;
  offset?: number;
  limit?: number;
  old?: string;
  new?: string;
  all?: boolean;
  pat?: string;
  cmd?: string;
}

function read(args: ToolArgs): string {
  const lines = readFileSync(args.path!, "utf-8").split("\n");
  const offset = args.offset ?? 0;
  const limit = args.limit ?? lines.length;
  const selected = lines.slice(offset, offset + limit);
  return selected
    .map((line, idx) => `${String(offset + idx + 1).padStart(4)}| ${line}`)
    .join("\n");
}

function write(args: ToolArgs): string {
  writeFileSync(args.path!, args.content!);
  return "ok";
}

function edit(args: ToolArgs): string {
  const text = readFileSync(args.path!, "utf-8");
  const old = args.old!;
  const newStr = args.new!;

  if (!text.includes(old)) {
    return "error: old_string not found";
  }

  const count = text.split(old).length - 1;
  if (!args.all && count > 1) {
    return `error: old_string appears ${count} times, must be unique (use all=true)`;
  }

  const replacement = args.all
    ? text.replaceAll(old, newStr)
    : text.replace(old, newStr);
  writeFileSync(args.path!, replacement);
  return "ok";
}

function globTool(args: ToolArgs): string {
  const basePath = args.path ?? ".";
  const pattern = `${basePath}/${args.pat!}`.replace("//", "/");
  const files = globSync(pattern, { nodir: false });

  const sorted = files
    .map((f) => {
      try {
        return { path: f, mtime: statSync(f).mtimeMs };
      } catch {
        return { path: f, mtime: 0 };
      }
    })
    .sort((a, b) => b.mtime - a.mtime)
    .map((f) => f.path);

  return sorted.join("\n") || "none";
}

function grep(args: ToolArgs): string {
  const pattern = new RegExp(args.pat!);
  const basePath = args.path ?? ".";
  const files = globSync(`${basePath}/**/*`, { nodir: true });
  const hits: string[] = [];

  for (const filepath of files) {
    try {
      const lines = readFileSync(filepath, "utf-8").split("\n");
      lines.forEach((line, idx) => {
        if (pattern.test(line)) {
          hits.push(`${filepath}:${idx + 1}:${line}`);
        }
      });
    } catch {
      // skip unreadable files
    }
    if (hits.length >= 50) break;
  }

  return hits.slice(0, 50).join("\n") || "none";
}

function bash(args: ToolArgs): string {
  try {
    const result = execSync(args.cmd!, {
      encoding: "utf-8",
      timeout: 30000,
      stdio: ["pipe", "pipe", "pipe"],
    });
    return result.trim() || "(empty)";
  } catch (err: unknown) {
    const execErr = err as { stdout?: string; stderr?: string };
    return ((execErr.stdout ?? "") + (execErr.stderr ?? "")).trim() || "(empty)";
  }
}

// --- Tool definitions ---

type ToolFn = (args: ToolArgs) => string;

interface ToolDef {
  description: string;
  params: Record<string, string>;
  fn: ToolFn;
}

const TOOLS: Record<string, ToolDef> = {
  read: {
    description: "Read file with line numbers (file path, not directory)",
    params: { path: "string", offset: "integer?", limit: "integer?" },
    fn: read,
  },
  write: {
    description: "Write content to file",
    params: { path: "string", content: "string" },
    fn: write,
  },
  edit: {
    description:
      "Replace old with new in file (old must be unique unless all=true)",
    params: { path: "string", old: "string", new: "string", all: "boolean?" },
    fn: edit,
  },
  glob: {
    description: "Find files by pattern, sorted by mtime",
    params: { pat: "string", path: "string?" },
    fn: globTool,
  },
  grep: {
    description: "Search files for regex pattern",
    params: { pat: "string", path: "string?" },
    fn: grep,
  },
  bash: {
    description: "Run shell command",
    params: { cmd: "string" },
    fn: bash,
  },
};

function runTool(name: string, args: ToolArgs): string {
  try {
    return TOOLS[name].fn(args);
  } catch (err) {
    return `error: ${err}`;
  }
}

function makeSchema() {
  return Object.entries(TOOLS).map(([name, { description, params }]) => {
    const properties: Record<string, { type: string }> = {};
    const required: string[] = [];

    for (const [paramName, paramType] of Object.entries(params)) {
      const isOptional = paramType.endsWith("?");
      const baseType = paramType.replace("?", "");
      properties[paramName] = { type: baseType };
      if (!isOptional) {
        required.push(paramName);
      }
    }

    return {
      name,
      description,
      input_schema: {
        type: "object",
        properties,
        required,
      },
    };
  });
}

async function callApi(
  messages: Array<{ role: string; content: unknown }>,
  systemPrompt: string
) {
  const response = await fetch(API_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "x-api-key": process.env.ANTHROPIC_API_KEY ?? "",
      "anthropic-version": "2023-06-01",
    },
    body: JSON.stringify({
      model: MODEL,
      max_tokens: 8192,
      system: systemPrompt,
      messages,
      tools: makeSchema(),
    }),
  });

  return response.json();
}

function separator(): string {
  const cols = process.stdout.columns ?? 80;
  return `${DIM}${"─".repeat(Math.min(cols, 80))}${RESET}`;
}

function renderMarkdown(text: string): string {
  return text.replace(/\*\*(.+?)\*\*/g, `${BOLD}$1${RESET}`);
}

async function main() {
  console.log(`${BOLD}nanocode${RESET} | ${DIM}${MODEL} | ${process.cwd()}${RESET}\n`);

  const messages: Array<{ role: string; content: unknown }> = [];
  const systemPrompt = `Concise coding assistant. cwd: ${process.cwd()}`;

  const rl = createInterface({
    input: process.stdin,
    output: process.stdout,
  });

  const prompt = (): Promise<string> =>
    new Promise((resolve) => {
      rl.question(`${BOLD}${BLUE}❯${RESET} `, resolve);
    });

  while (true) {
    try {
      console.log(separator());
      const userInput = (await prompt()).trim();
      console.log(separator());

      if (!userInput) continue;
      if (userInput === "/q" || userInput === "exit") break;
      if (userInput === "/c") {
        messages.length = 0;
        console.log(`${GREEN}⏺ Cleared conversation${RESET}`);
        continue;
      }

      messages.push({ role: "user", content: userInput });

      // agentic loop: keep calling API until no more tool calls
      while (true) {
        const response = await callApi(messages, systemPrompt);
        const contentBlocks = response.content ?? [];
        const toolResults: Array<{
          type: string;
          tool_use_id: string;
          content: string;
        }> = [];

        for (const block of contentBlocks) {
          if (block.type === "text") {
            console.log(`\n${CYAN}⏺${RESET} ${renderMarkdown(block.text)}`);
          }

          if (block.type === "tool_use") {
            const toolName = block.name;
            const toolArgs = block.input;
            const argPreview = String(Object.values(toolArgs)[0]).slice(0, 50);
            console.log(
              `\n${GREEN}⏺ ${toolName.charAt(0).toUpperCase() + toolName.slice(1)}${RESET}(${DIM}${argPreview}${RESET})`
            );

            const result = runTool(toolName, toolArgs);
            const resultLines = result.split("\n");
            let preview = resultLines[0].slice(0, 60);
            if (resultLines.length > 1) {
              preview += ` ... +${resultLines.length - 1} lines`;
            } else if (resultLines[0].length > 60) {
              preview += "...";
            }
            console.log(`  ${DIM}⎿  ${preview}${RESET}`);

            toolResults.push({
              type: "tool_result",
              tool_use_id: block.id,
              content: result,
            });
          }
        }

        messages.push({ role: "assistant", content: contentBlocks });

        if (toolResults.length === 0) break;
        messages.push({ role: "user", content: toolResults });
      }

      console.log();
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ERR_USE_AFTER_CLOSE") break;
      console.log(`${RED}⏺ Error: ${err}${RESET}`);
    }
  }

  rl.close();
}

main();
