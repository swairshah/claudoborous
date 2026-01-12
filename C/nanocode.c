/* nanocode - minimal claude code alternative in C */

#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <dirent.h>
#include <regex.h>
#include <glob.h>
#include <curl/curl.h>
#include <cjson/cJSON.h>

#define API_URL "https://api.anthropic.com/v1/messages"
#define MODEL "claude-sonnet-4-20250514"
#define MAX_TOKENS 8192
#define MAX_RESPONSE_SIZE (1024 * 1024)
#define MAX_PATH_LEN 4096
#define MAX_LINE_LEN 4096

/* ANSI colors */
#define RESET   "\033[0m"
#define BOLD    "\033[1m"
#define DIM     "\033[2m"
#define BLUE    "\033[34m"
#define CYAN    "\033[36m"
#define GREEN   "\033[32m"
#define YELLOW  "\033[33m"
#define RED     "\033[31m"

/* Response buffer for curl */
typedef struct {
    char *data;
    size_t size;
} response_buffer_t;

/* Message structure */
typedef struct {
    cJSON *messages;
} conversation_t;

/* --- Utility functions --- */

static char *read_file_contents(const char *path, size_t *out_size) {
    FILE *f = fopen(path, "r");
    if (!f) return NULL;
    
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    
    char *buf = malloc(size + 1);
    if (!buf) { fclose(f); return NULL; }
    
    size_t read_size = fread(buf, 1, size, f);
    buf[read_size] = '\0';
    fclose(f);
    
    if (out_size) *out_size = read_size;
    return buf;
}

static int write_file_contents(const char *path, const char *content) {
    FILE *f = fopen(path, "w");
    if (!f) return -1;
    fputs(content, f);
    fclose(f);
    return 0;
}

static int count_lines(const char *str) {
    int count = 0;
    for (const char *p = str; *p; p++) {
        if (*p == '\n') count++;
    }
    return count;
}

static char *str_replace(const char *haystack, const char *needle, const char *replacement, int all) {
    size_t needle_len = strlen(needle);
    size_t repl_len = strlen(replacement);
    size_t haystack_len = strlen(haystack);
    
    /* Count occurrences */
    int count = 0;
    const char *p = haystack;
    while ((p = strstr(p, needle))) {
        count++;
        p += needle_len;
    }
    if (count == 0) return NULL;
    
    /* Allocate result */
    int replacements = all ? count : 1;
    size_t new_size = haystack_len + replacements * (repl_len - needle_len) + 1;
    char *result = malloc(new_size);
    if (!result) return NULL;
    
    /* Perform replacement */
    char *dst = result;
    p = haystack;
    int done = 0;
    while (*p) {
        if ((!all && done) || strncmp(p, needle, needle_len) != 0) {
            *dst++ = *p++;
        } else {
            memcpy(dst, replacement, repl_len);
            dst += repl_len;
            p += needle_len;
            done = 1;
        }
    }
    *dst = '\0';
    return result;
}

/* --- Tool implementations --- */

static char *tool_read(cJSON *args) {
    cJSON *path_item = cJSON_GetObjectItem(args, "path");
    cJSON *offset_item = cJSON_GetObjectItem(args, "offset");
    cJSON *limit_item = cJSON_GetObjectItem(args, "limit");
    
    if (!path_item || !cJSON_IsString(path_item)) {
        return strdup("error: path required");
    }
    
    FILE *f = fopen(path_item->valuestring, "r");
    if (!f) {
        char *err = malloc(256);
        snprintf(err, 256, "error: cannot open %s", path_item->valuestring);
        return err;
    }
    
    int offset = offset_item && cJSON_IsNumber(offset_item) ? offset_item->valueint : 0;
    int limit = limit_item && cJSON_IsNumber(limit_item) ? limit_item->valueint : 999999;
    
    char *result = malloc(MAX_RESPONSE_SIZE);
    result[0] = '\0';
    size_t result_len = 0;
    
    char line[MAX_LINE_LEN];
    int line_num = 0;
    while (fgets(line, sizeof(line), f)) {
        line_num++;
        if (line_num <= offset) continue;
        if (line_num > offset + limit) break;
        
        char numbered[MAX_LINE_LEN + 16];
        int len = snprintf(numbered, sizeof(numbered), "%4d| %s", line_num, line);
        if (result_len + len < MAX_RESPONSE_SIZE - 1) {
            strcat(result, numbered);
            result_len += len;
        }
    }
    fclose(f);
    
    if (result[0] == '\0') {
        strcpy(result, "(empty file)");
    }
    return result;
}

static char *tool_write(cJSON *args) {
    cJSON *path_item = cJSON_GetObjectItem(args, "path");
    cJSON *content_item = cJSON_GetObjectItem(args, "content");
    
    if (!path_item || !content_item) {
        return strdup("error: path and content required");
    }
    
    if (write_file_contents(path_item->valuestring, content_item->valuestring) < 0) {
        return strdup("error: write failed");
    }
    return strdup("ok");
}

static char *tool_edit(cJSON *args) {
    cJSON *path_item = cJSON_GetObjectItem(args, "path");
    cJSON *old_item = cJSON_GetObjectItem(args, "old");
    cJSON *new_item = cJSON_GetObjectItem(args, "new");
    cJSON *all_item = cJSON_GetObjectItem(args, "all");
    
    if (!path_item || !old_item || !new_item) {
        return strdup("error: path, old, and new required");
    }
    
    char *content = read_file_contents(path_item->valuestring, NULL);
    if (!content) {
        return strdup("error: cannot read file");
    }
    
    const char *old_str = old_item->valuestring;
    int do_all = all_item && cJSON_IsTrue(all_item);
    
    /* Check if old string exists */
    if (!strstr(content, old_str)) {
        free(content);
        return strdup("error: old_string not found");
    }
    
    /* Count occurrences */
    int count = 0;
    const char *p = content;
    while ((p = strstr(p, old_str))) {
        count++;
        p += strlen(old_str);
    }
    
    if (!do_all && count > 1) {
        free(content);
        char *err = malloc(128);
        snprintf(err, 128, "error: old_string appears %d times, must be unique (use all=true)", count);
        return err;
    }
    
    char *result = str_replace(content, old_str, new_item->valuestring, do_all);
    free(content);
    
    if (!result) {
        return strdup("error: replacement failed");
    }
    
    if (write_file_contents(path_item->valuestring, result) < 0) {
        free(result);
        return strdup("error: write failed");
    }
    free(result);
    return strdup("ok");
}

static int mtime_compare(const void *a, const void *b) {
    const char *path_a = *(const char **)a;
    const char *path_b = *(const char **)b;
    struct stat sa, sb;
    
    if (stat(path_a, &sa) < 0) return 1;
    if (stat(path_b, &sb) < 0) return -1;
    
    /* Reverse order (newest first) */
    if (sb.st_mtime > sa.st_mtime) return 1;
    if (sb.st_mtime < sa.st_mtime) return -1;
    return 0;
}

static char *tool_glob(cJSON *args) {
    cJSON *pat_item = cJSON_GetObjectItem(args, "pat");
    cJSON *path_item = cJSON_GetObjectItem(args, "path");
    
    if (!pat_item) {
        return strdup("error: pat required");
    }
    
    char pattern[MAX_PATH_LEN];
    const char *base_path = path_item && cJSON_IsString(path_item) ? path_item->valuestring : ".";
    snprintf(pattern, sizeof(pattern), "%s/%s", base_path, pat_item->valuestring);
    
    glob_t glob_result;
    int ret = glob(pattern, GLOB_TILDE | GLOB_BRACE, NULL, &glob_result);
    
    if (ret != 0 || glob_result.gl_pathc == 0) {
        globfree(&glob_result);
        return strdup("none");
    }
    
    /* Sort by mtime */
    qsort(glob_result.gl_pathv, glob_result.gl_pathc, sizeof(char *), mtime_compare);
    
    char *result = malloc(MAX_RESPONSE_SIZE);
    result[0] = '\0';
    size_t result_len = 0;
    
    for (size_t i = 0; i < glob_result.gl_pathc && result_len < MAX_RESPONSE_SIZE - MAX_PATH_LEN; i++) {
        if (i > 0) strcat(result, "\n");
        strcat(result, glob_result.gl_pathv[i]);
        result_len = strlen(result);
    }
    
    globfree(&glob_result);
    return result;
}

static void grep_recursive(const char *dir_path, regex_t *regex, char *result, size_t *result_len, int *hits) {
    DIR *dir = opendir(dir_path);
    if (!dir) return;
    
    struct dirent *entry;
    while ((entry = readdir(dir)) && *hits < 50) {
        if (entry->d_name[0] == '.') continue;
        
        char full_path[MAX_PATH_LEN];
        snprintf(full_path, sizeof(full_path), "%s/%s", dir_path, entry->d_name);
        
        struct stat st;
        if (stat(full_path, &st) < 0) continue;
        
        if (S_ISDIR(st.st_mode)) {
            grep_recursive(full_path, regex, result, result_len, hits);
        } else if (S_ISREG(st.st_mode)) {
            FILE *f = fopen(full_path, "r");
            if (!f) continue;
            
            char line[MAX_LINE_LEN];
            int line_num = 0;
            while (fgets(line, sizeof(line), f) && *hits < 50) {
                line_num++;
                if (regexec(regex, line, 0, NULL, 0) == 0) {
                    /* Remove trailing newline */
                    size_t len = strlen(line);
                    if (len > 0 && line[len-1] == '\n') line[len-1] = '\0';
                    
                    char match[MAX_LINE_LEN + MAX_PATH_LEN];
                    int match_len = snprintf(match, sizeof(match), "%s:%d:%s\n", full_path, line_num, line);
                    
                    if (*result_len + match_len < MAX_RESPONSE_SIZE - 1) {
                        strcat(result, match);
                        *result_len += match_len;
                        (*hits)++;
                    }
                }
            }
            fclose(f);
        }
    }
    closedir(dir);
}

static char *tool_grep(cJSON *args) {
    cJSON *pat_item = cJSON_GetObjectItem(args, "pat");
    cJSON *path_item = cJSON_GetObjectItem(args, "path");
    
    if (!pat_item) {
        return strdup("error: pat required");
    }
    
    regex_t regex;
    if (regcomp(&regex, pat_item->valuestring, REG_EXTENDED | REG_NOSUB) != 0) {
        return strdup("error: invalid regex");
    }
    
    const char *base_path = path_item && cJSON_IsString(path_item) ? path_item->valuestring : ".";
    
    char *result = malloc(MAX_RESPONSE_SIZE);
    result[0] = '\0';
    size_t result_len = 0;
    int hits = 0;
    
    grep_recursive(base_path, &regex, result, &result_len, &hits);
    regfree(&regex);
    
    if (result[0] == '\0') {
        strcpy(result, "none");
    } else if (result_len > 0 && result[result_len - 1] == '\n') {
        result[result_len - 1] = '\0';
    }
    
    return result;
}

static char *tool_bash(cJSON *args) {
    cJSON *cmd_item = cJSON_GetObjectItem(args, "cmd");
    
    if (!cmd_item) {
        return strdup("error: cmd required");
    }
    
    FILE *fp = popen(cmd_item->valuestring, "r");
    if (!fp) {
        return strdup("error: failed to execute command");
    }
    
    char *result = malloc(MAX_RESPONSE_SIZE);
    result[0] = '\0';
    size_t result_len = 0;
    
    char buf[4096];
    while (fgets(buf, sizeof(buf), fp)) {
        size_t len = strlen(buf);
        if (result_len + len < MAX_RESPONSE_SIZE - 1) {
            strcat(result, buf);
            result_len += len;
        }
    }
    pclose(fp);
    
    /* Trim trailing whitespace */
    while (result_len > 0 && (result[result_len-1] == '\n' || result[result_len-1] == ' ')) {
        result[--result_len] = '\0';
    }
    
    if (result[0] == '\0') {
        strcpy(result, "(empty)");
    }
    return result;
}

/* --- Tool dispatch --- */

typedef char *(*tool_fn_t)(cJSON *args);

typedef struct {
    const char *name;
    const char *description;
    const char *schema;  /* JSON schema as string */
    tool_fn_t fn;
} tool_def_t;

static tool_def_t tools[] = {
    {
        "read",
        "Read file with line numbers (file path, not directory)",
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}",
        tool_read
    },
    {
        "write",
        "Write content to file",
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
        tool_write
    },
    {
        "edit",
        "Replace old with new in file (old must be unique unless all=true)",
        "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"},\"all\":{\"type\":\"boolean\"}},\"required\":[\"path\",\"old\",\"new\"]}",
        tool_edit
    },
    {
        "glob",
        "Find files by pattern, sorted by mtime",
        "{\"type\":\"object\",\"properties\":{\"pat\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pat\"]}",
        tool_glob
    },
    {
        "grep",
        "Search files for regex pattern",
        "{\"type\":\"object\",\"properties\":{\"pat\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pat\"]}",
        tool_grep
    },
    {
        "bash",
        "Run shell command",
        "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"}},\"required\":[\"cmd\"]}",
        tool_bash
    },
    {NULL, NULL, NULL, NULL}
};

static char *run_tool(const char *name, cJSON *args) {
    for (tool_def_t *t = tools; t->name; t++) {
        if (strcmp(t->name, name) == 0) {
            return t->fn(args);
        }
    }
    return strdup("error: unknown tool");
}

static cJSON *make_tool_schema(void) {
    cJSON *arr = cJSON_CreateArray();
    for (tool_def_t *t = tools; t->name; t++) {
        cJSON *tool = cJSON_CreateObject();
        cJSON_AddStringToObject(tool, "name", t->name);
        cJSON_AddStringToObject(tool, "description", t->description);
        cJSON_AddItemToObject(tool, "input_schema", cJSON_Parse(t->schema));
        cJSON_AddItemToArray(arr, tool);
    }
    return arr;
}

/* --- API communication --- */

static size_t write_callback(void *contents, size_t size, size_t nmemb, void *userp) {
    size_t realsize = size * nmemb;
    response_buffer_t *buf = (response_buffer_t *)userp;
    
    char *ptr = realloc(buf->data, buf->size + realsize + 1);
    if (!ptr) return 0;
    
    buf->data = ptr;
    memcpy(&(buf->data[buf->size]), contents, realsize);
    buf->size += realsize;
    buf->data[buf->size] = '\0';
    
    return realsize;
}

static cJSON *call_api(cJSON *messages, const char *system_prompt) {
    const char *api_key = getenv("ANTHROPIC_API_KEY");
    if (!api_key) {
        fprintf(stderr, RED "Error: ANTHROPIC_API_KEY not set\n" RESET);
        return NULL;
    }
    
    /* Build request body */
    cJSON *request = cJSON_CreateObject();
    cJSON_AddStringToObject(request, "model", MODEL);
    cJSON_AddNumberToObject(request, "max_tokens", MAX_TOKENS);
    cJSON_AddStringToObject(request, "system", system_prompt);
    cJSON_AddItemToObject(request, "messages", cJSON_Duplicate(messages, 1));
    cJSON_AddItemToObject(request, "tools", make_tool_schema());
    
    char *request_str = cJSON_PrintUnformatted(request);
    cJSON_Delete(request);
    
    /* Setup curl */
    CURL *curl = curl_easy_init();
    if (!curl) {
        free(request_str);
        return NULL;
    }
    
    response_buffer_t response = {.data = malloc(1), .size = 0};
    response.data[0] = '\0';
    
    struct curl_slist *headers = NULL;
    headers = curl_slist_append(headers, "Content-Type: application/json");
    
    char auth_header[256];
    snprintf(auth_header, sizeof(auth_header), "x-api-key: %s", api_key);
    headers = curl_slist_append(headers, auth_header);
    headers = curl_slist_append(headers, "anthropic-version: 2023-06-01");
    
    curl_easy_setopt(curl, CURLOPT_URL, API_URL);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, request_str);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_callback);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &response);
    
    CURLcode res = curl_easy_perform(curl);
    
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    free(request_str);
    
    if (res != CURLE_OK) {
        fprintf(stderr, RED "Curl error: %s\n" RESET, curl_easy_strerror(res));
        free(response.data);
        return NULL;
    }
    
    cJSON *json = cJSON_Parse(response.data);
    free(response.data);
    
    return json;
}

/* --- UI helpers --- */

static void print_separator(void) {
    int cols = 80;
#ifdef TIOCGWINSZ
    struct winsize w;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0 && w.ws_col > 0) {
        cols = w.ws_col < 80 ? w.ws_col : 80;
    }
#endif
    printf(DIM);
    for (int i = 0; i < cols; i++) printf("─");
    printf(RESET "\n");
}

static void print_markdown(const char *text) {
    /* Simple bold replacement: **text** -> bold */
    const char *p = text;
    while (*p) {
        if (p[0] == '*' && p[1] == '*') {
            const char *end = strstr(p + 2, "**");
            if (end) {
                printf(BOLD);
                fwrite(p + 2, 1, end - (p + 2), stdout);
                printf(RESET);
                p = end + 2;
                continue;
            }
        }
        putchar(*p++);
    }
}

/* --- Main loop --- */

int main(void) {
    char cwd[MAX_PATH_LEN];
    if (!getcwd(cwd, sizeof(cwd))) {
        strcpy(cwd, ".");
    }
    
    printf(BOLD "nanocode" RESET " | " DIM "%s | %s" RESET "\n\n", MODEL, cwd);
    
    curl_global_init(CURL_GLOBAL_DEFAULT);
    
    cJSON *messages = cJSON_CreateArray();
    char system_prompt[MAX_PATH_LEN + 64];
    snprintf(system_prompt, sizeof(system_prompt), "Concise coding assistant. cwd: %s", cwd);
    
    char input[MAX_LINE_LEN];
    
    while (1) {
        print_separator();
        printf(BOLD BLUE "❯" RESET " ");
        fflush(stdout);
        
        if (!fgets(input, sizeof(input), stdin)) {
            break;
        }
        
        /* Trim newline */
        size_t len = strlen(input);
        if (len > 0 && input[len-1] == '\n') input[len-1] = '\0';
        
        /* Skip empty input */
        if (input[0] == '\0') continue;
        
        print_separator();
        
        /* Commands */
        if (strcmp(input, "/q") == 0 || strcmp(input, "exit") == 0) {
            break;
        }
        if (strcmp(input, "/c") == 0) {
            cJSON_Delete(messages);
            messages = cJSON_CreateArray();
            printf(GREEN "⏺ Cleared conversation" RESET "\n");
            continue;
        }
        
        /* Add user message */
        cJSON *user_msg = cJSON_CreateObject();
        cJSON_AddStringToObject(user_msg, "role", "user");
        cJSON_AddStringToObject(user_msg, "content", input);
        cJSON_AddItemToArray(messages, user_msg);
        
        /* Agentic loop */
        while (1) {
            cJSON *response = call_api(messages, system_prompt);
            if (!response) {
                printf(RED "⏺ API error" RESET "\n");
                break;
            }
            
            cJSON *content = cJSON_GetObjectItem(response, "content");
            if (!content || !cJSON_IsArray(content)) {
                cJSON_Delete(response);
                break;
            }
            
            cJSON *tool_results = cJSON_CreateArray();
            int has_tool_use = 0;
            
            cJSON *block;
            cJSON_ArrayForEach(block, content) {
                cJSON *type = cJSON_GetObjectItem(block, "type");
                if (!type) continue;
                
                if (strcmp(type->valuestring, "text") == 0) {
                    cJSON *text = cJSON_GetObjectItem(block, "text");
                    if (text) {
                        printf("\n" CYAN "⏺" RESET " ");
                        print_markdown(text->valuestring);
                        printf("\n");
                    }
                }
                
                if (strcmp(type->valuestring, "tool_use") == 0) {
                    has_tool_use = 1;
                    cJSON *name = cJSON_GetObjectItem(block, "name");
                    cJSON *id = cJSON_GetObjectItem(block, "id");
                    cJSON *input_args = cJSON_GetObjectItem(block, "input");
                    
                    if (name && id && input_args) {
                        /* Preview first arg */
                        char preview[64] = "";
                        cJSON *first = input_args->child;
                        if (first && cJSON_IsString(first)) {
                            snprintf(preview, sizeof(preview), "%.50s", first->valuestring);
                        }
                        
                        printf("\n" GREEN "⏺ %c%s" RESET "(" DIM "%s" RESET ")\n",
                               name->valuestring[0] - 32, name->valuestring + 1, preview);
                        
                        char *result = run_tool(name->valuestring, input_args);
                        
                        /* Preview result */
                        char result_preview[64];
                        strncpy(result_preview, result, 60);
                        result_preview[60] = '\0';
                        char *nl = strchr(result_preview, '\n');
                        if (nl) {
                            int lines = count_lines(result);
                            snprintf(nl, sizeof(result_preview) - (nl - result_preview),
                                    " ... +%d lines", lines);
                        } else if (strlen(result) > 60) {
                            strcat(result_preview, "...");
                        }
                        printf("  " DIM "⎿  %s" RESET "\n", result_preview);
                        
                        /* Add tool result */
                        cJSON *tool_result = cJSON_CreateObject();
                        cJSON_AddStringToObject(tool_result, "type", "tool_result");
                        cJSON_AddStringToObject(tool_result, "tool_use_id", id->valuestring);
                        cJSON_AddStringToObject(tool_result, "content", result);
                        cJSON_AddItemToArray(tool_results, tool_result);
                        
                        free(result);
                    }
                }
            }
            
            /* Add assistant message */
            cJSON *assistant_msg = cJSON_CreateObject();
            cJSON_AddStringToObject(assistant_msg, "role", "assistant");
            cJSON_AddItemToObject(assistant_msg, "content", cJSON_Duplicate(content, 1));
            cJSON_AddItemToArray(messages, assistant_msg);
            
            cJSON_Delete(response);
            
            if (!has_tool_use || cJSON_GetArraySize(tool_results) == 0) {
                cJSON_Delete(tool_results);
                break;
            }
            
            /* Add tool results as user message */
            cJSON *results_msg = cJSON_CreateObject();
            cJSON_AddStringToObject(results_msg, "role", "user");
            cJSON_AddItemToObject(results_msg, "content", tool_results);
            cJSON_AddItemToArray(messages, results_msg);
        }
        
        printf("\n");
    }
    
    cJSON_Delete(messages);
    curl_global_cleanup();
    
    return 0;
}
