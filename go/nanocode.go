// nanocode - minimal claude code alternative
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const (
	apiURL = "https://api.anthropic.com/v1/messages"
	model  = "claude-opus-4-5"
)

// ANSI colors
const (
	reset  = "\033[0m"
	bold   = "\033[1m"
	dim    = "\033[2m"
	blue   = "\033[34m"
	cyan   = "\033[36m"
	green  = "\033[32m"
	yellow = "\033[33m"
	red    = "\033[31m"
)

// Tool argument types
type ToolArgs map[string]any

// --- Tool implementations ---

func toolRead(args ToolArgs) string {
	path, _ := args["path"].(string)
	file, err := os.Open(path)
	if err != nil {
		return fmt.Sprintf("error: %v", err)
	}
	defer file.Close()

	var lines []string
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		lines = append(lines, scanner.Text())
	}
	if err := scanner.Err(); err != nil {
		return fmt.Sprintf("error: %v", err)
	}

	offset := 0
	if v, ok := args["offset"].(float64); ok {
		offset = int(v)
	}
	limit := len(lines)
	if v, ok := args["limit"].(float64); ok {
		limit = int(v)
	}

	end := offset + limit
	if end > len(lines) {
		end = len(lines)
	}
	if offset > len(lines) {
		offset = len(lines)
	}

	var result strings.Builder
	for i := offset; i < end; i++ {
		result.WriteString(fmt.Sprintf("%4d| %s\n", i+1, lines[i]))
	}
	return result.String()
}

func toolWrite(args ToolArgs) string {
	path, _ := args["path"].(string)
	content, _ := args["content"].(string)
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		return fmt.Sprintf("error: %v", err)
	}
	return "ok"
}

func toolEdit(args ToolArgs) string {
	path, _ := args["path"].(string)
	oldStr, _ := args["old"].(string)
	newStr, _ := args["new"].(string)
	replaceAll, _ := args["all"].(bool)

	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Sprintf("error: %v", err)
	}
	text := string(data)

	if !strings.Contains(text, oldStr) {
		return "error: old_string not found"
	}

	count := strings.Count(text, oldStr)
	if !replaceAll && count > 1 {
		return fmt.Sprintf("error: old_string appears %d times, must be unique (use all=true)", count)
	}

	var replacement string
	if replaceAll {
		replacement = strings.ReplaceAll(text, oldStr, newStr)
	} else {
		replacement = strings.Replace(text, oldStr, newStr, 1)
	}

	if err := os.WriteFile(path, []byte(replacement), 0644); err != nil {
		return fmt.Sprintf("error: %v", err)
	}
	return "ok"
}

func toolGlob(args ToolArgs) string {
	pat, _ := args["pat"].(string)
	basePath := "."
	if v, ok := args["path"].(string); ok && v != "" {
		basePath = v
	}

	pattern := filepath.Join(basePath, pat)
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return fmt.Sprintf("error: %v", err)
	}

	// Sort by mtime (most recent first)
	type fileInfo struct {
		path  string
		mtime time.Time
	}
	var files []fileInfo
	for _, m := range matches {
		info, err := os.Stat(m)
		if err != nil {
			files = append(files, fileInfo{m, time.Time{}})
			continue
		}
		files = append(files, fileInfo{m, info.ModTime()})
	}
	sort.Slice(files, func(i, j int) bool {
		return files[i].mtime.After(files[j].mtime)
	})

	var result []string
	for _, f := range files {
		result = append(result, f.path)
	}

	if len(result) == 0 {
		return "none"
	}
	return strings.Join(result, "\n")
}

func toolGrep(args ToolArgs) string {
	pat, _ := args["pat"].(string)
	basePath := "."
	if v, ok := args["path"].(string); ok && v != "" {
		basePath = v
	}

	re, err := regexp.Compile(pat)
	if err != nil {
		return fmt.Sprintf("error: %v", err)
	}

	var hits []string
	_ = filepath.Walk(basePath, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return nil
		}
		file, err := os.Open(path)
		if err != nil {
			return nil
		}
		defer file.Close()

		scanner := bufio.NewScanner(file)
		lineNum := 0
		for scanner.Scan() {
			lineNum++
			line := scanner.Text()
			if re.MatchString(line) {
				hits = append(hits, fmt.Sprintf("%s:%d:%s", path, lineNum, line))
				if len(hits) >= 50 {
					return filepath.SkipAll
				}
			}
		}
		return nil
	})

	if len(hits) == 0 {
		return "none"
	}
	return strings.Join(hits, "\n")
}

func toolBash(args ToolArgs) string {
	cmdStr, _ := args["cmd"].(string)
	cmd := exec.Command("sh", "-c", cmdStr)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	done := make(chan error, 1)
	go func() {
		done <- cmd.Run()
	}()

	select {
	case <-time.After(30 * time.Second):
		_ = cmd.Process.Kill()
		return "error: timeout"
	case <-done:
	}

	result := strings.TrimSpace(stdout.String() + stderr.String())
	if result == "" {
		return "(empty)"
	}
	return result
}

// --- Tool definitions ---

type toolDef struct {
	description string
	schema      map[string]string
	fn          func(ToolArgs) string
}

var tools = map[string]toolDef{
	"read": {
		"Read file with line numbers (file path, not directory)",
		map[string]string{"path": "string", "offset": "integer?", "limit": "integer?"},
		toolRead,
	},
	"write": {
		"Write content to file",
		map[string]string{"path": "string", "content": "string"},
		toolWrite,
	},
	"edit": {
		"Replace old with new in file (old must be unique unless all=true)",
		map[string]string{"path": "string", "old": "string", "new": "string", "all": "boolean?"},
		toolEdit,
	},
	"glob": {
		"Find files by pattern, sorted by mtime",
		map[string]string{"pat": "string", "path": "string?"},
		toolGlob,
	},
	"grep": {
		"Search files for regex pattern",
		map[string]string{"pat": "string", "path": "string?"},
		toolGrep,
	},
	"bash": {
		"Run shell command",
		map[string]string{"cmd": "string"},
		toolBash,
	},
}

func runTool(name string, args ToolArgs) string {
	tool, ok := tools[name]
	if !ok {
		return fmt.Sprintf("error: unknown tool %s", name)
	}
	return tool.fn(args)
}

func makeSchema() []map[string]any {
	var result []map[string]any
	for name, tool := range tools {
		properties := make(map[string]any)
		var required []string
		for paramName, paramType := range tool.schema {
			isOptional := strings.HasSuffix(paramType, "?")
			baseType := strings.TrimSuffix(paramType, "?")
			properties[paramName] = map[string]string{"type": baseType}
			if !isOptional {
				required = append(required, paramName)
			}
		}
		result = append(result, map[string]any{
			"name":        name,
			"description": tool.description,
			"input_schema": map[string]any{
				"type":       "object",
				"properties": properties,
				"required":   required,
			},
		})
	}
	return result
}

// API types
type message struct {
	Role    string `json:"role"`
	Content any    `json:"content"`
}

type apiRequest struct {
	Model     string           `json:"model"`
	MaxTokens int              `json:"max_tokens"`
	System    string           `json:"system"`
	Messages  []message        `json:"messages"`
	Tools     []map[string]any `json:"tools"`
}

type contentBlock struct {
	Type  string   `json:"type"`
	Text  string   `json:"text,omitempty"`
	ID    string   `json:"id,omitempty"`
	Name  string   `json:"name,omitempty"`
	Input ToolArgs `json:"input,omitempty"`
}

type apiResponse struct {
	Content []contentBlock `json:"content"`
}

func callAPI(messages []message, systemPrompt string) (*apiResponse, error) {
	reqBody := apiRequest{
		Model:     model,
		MaxTokens: 8192,
		System:    systemPrompt,
		Messages:  messages,
		Tools:     makeSchema(),
	}

	jsonData, err := json.Marshal(reqBody)
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequest("POST", apiURL, bytes.NewBuffer(jsonData))
	if err != nil {
		return nil, err
	}

	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("x-api-key", os.Getenv("ANTHROPIC_API_KEY"))
	req.Header.Set("anthropic-version", "2023-06-01")

	client := &http.Client{Timeout: 120 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}

	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("API error %d: %s", resp.StatusCode, string(body))
	}

	var apiResp apiResponse
	if err := json.Unmarshal(body, &apiResp); err != nil {
		return nil, err
	}

	return &apiResp, nil
}

func separator() string {
	width := 80
	return dim + strings.Repeat("─", width) + reset
}

func renderMarkdown(text string) string {
	re := regexp.MustCompile(`\*\*(.+?)\*\*`)
	return re.ReplaceAllString(text, bold+"$1"+reset)
}

func main() {
	cwd, _ := os.Getwd()
	fmt.Printf("%snanocode%s | %s%s | %s%s\n\n", bold, reset, dim, model, cwd, reset)

	messages := []message{}
	systemPrompt := fmt.Sprintf("Concise coding assistant. cwd: %s", cwd)
	reader := bufio.NewReader(os.Stdin)

	for {
		fmt.Println(separator())
		fmt.Printf("%s%s❯%s ", bold, blue, reset)

		userInput, err := reader.ReadString('\n')
		if err != nil {
			break
		}
		userInput = strings.TrimSpace(userInput)
		fmt.Println(separator())

		if userInput == "" {
			continue
		}
		if userInput == "/q" || userInput == "exit" {
			break
		}
		if userInput == "/c" {
			messages = []message{}
			fmt.Printf("%s⏺ Cleared conversation%s\n", green, reset)
			continue
		}

		messages = append(messages, message{Role: "user", Content: userInput})

		// Agentic loop: keep calling API until no more tool calls
		for {
			response, err := callAPI(messages, systemPrompt)
			if err != nil {
				fmt.Printf("%s⏺ Error: %v%s\n", red, err, reset)
				break
			}

			var toolResults []map[string]any

			for _, block := range response.Content {
				if block.Type == "text" {
					fmt.Printf("\n%s⏺%s %s\n", cyan, reset, renderMarkdown(block.Text))
				}

				if block.Type == "tool_use" {
					argPreview := ""
					for _, v := range block.Input {
						argPreview = fmt.Sprintf("%v", v)
						break
					}
					if len(argPreview) > 50 {
						argPreview = argPreview[:50]
					}
					fmt.Printf("\n%s⏺ %s%s(%s%s%s)\n", green, strings.Title(block.Name), reset, dim, argPreview, reset)

					result := runTool(block.Name, block.Input)
					resultLines := strings.Split(result, "\n")
					preview := resultLines[0]
					if len(preview) > 60 {
						preview = preview[:60] + "..."
					} else if len(resultLines) > 1 {
						preview += fmt.Sprintf(" ... +%d lines", len(resultLines)-1)
					}
					fmt.Printf("  %s⎿  %s%s\n", dim, preview, reset)

					toolResults = append(toolResults, map[string]any{
						"type":        "tool_result",
						"tool_use_id": block.ID,
						"content":     result,
					})
				}
			}

			messages = append(messages, message{Role: "assistant", Content: response.Content})

			if len(toolResults) == 0 {
				break
			}
			messages = append(messages, message{Role: "user", Content: toolResults})
		}

		fmt.Println()
	}
}
