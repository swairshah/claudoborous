I ran nanocode and asked it to read its sourcecode and reimplement in different languages. I had each session recorded with asciinema so that I had a replace later. The summary session looks something like (for typescript)

```   
User Message
└── 🔧 Read(nanocode.py), Glob(typescript/**/*), Read(nanocode.py)

⏺ Now I'll create the TypeScript implementation and package.json:
   └── 🔧 Bash(mkdir -p), Write(nanocode.ts), Write(nanocode.ts), Bash(bun), Bash(echo), Bash(bun)

⏺ The script runs (it timed out waiting for input). Let me verify it compiles without i...
   └── 🔧 Bash(bun), Bash(bun)

⏺ Need to fix the glob import (it's async in v11). Let me fix:
   └── 🔧 Edit(nanocode.ts), Bash(bun)

⏺ Done. Created `typescript/nanocode.ts` with: - Same tool implementations (read, write...
```

(To get the analysis you can run `python replay.py recordings/ts-sess.yml`)

The session break down was as follows (the messages are from model, I didn't interfere after the first message): 
```
Typescript 
5 messages │ 13 tool calls │ 2.3 min

Tool breakdown:
   Bash     ███████ 7
   Read     ██ 2
   Write    ██ 2
   Glob     █ 1
   Edit     █ 1
```

I did the same thing with C, rust, go, swift and zig (0.15.2).  

| Language       | Tool Calls | Messages | Session Time (Mins) |
| -------------- | ---------- | -------- | ------------------- |
| go             | 10         | 5        | 2.4                 |
| Swift          | 5          | 2        | 2.7 min             |
| Typescript     | 13         | 5        | 2.3                 |
| C              | 12         | 9        | 4                   |
| Rust           | 20         | 4        | 3.5                 |
| Zig (mem-leak) | 83         | 20       | 28.8                |
| Zig (fix)      | 35         | 8        | 10.9                |

It wrote, compiled and manually ran (with bash tool) nanocode clones for all langauges. It failed for zig.
## Zig issue and lessons 

Zig is a newish language and pre-1.0 release and there are usually breaking changes across major releases. Zig 0.15.2 likely wasn't in the model's pre or mid training data. After getting compile failures the model started generating tools to look up Zig's documentation in my computer 
```
⏺ Now I see the new Zig 0.15 API. Let me update the build.zig:
   └── 🔧 Write(build.zig), Bash(zig build)

⏺ The Zig 0.15 API has changed significantly. Let me check the new API:
   └── 🔧 Bash(cat main.zig), Bash(zig std), Bash(rm -f), Bash(zig build-exe), Bash(cat >), Bash(ls -la)

⏺ Good. Let me check the new Zig io API:
   └── 🔧 Bash(cat >), Bash(ls ), Bash(head -100), Bash(grep -r), Bash(grep -r), Bash(grep -r), Bash(cat >)

⏺ Good. Let me rewrite the main.zig for Zig 0.15:
   └── 🔧 Write(main.zig), Bash(zig build), Bash(zig build), Bash(grep -A), Edit(main.zig), Bash(zig build), Bash(grep -A), Bash(grep "pub)

⏺ I see, Zig 0.15 uses `.empty` as initialization and passes allocator to methods. Let ...
   └── 🔧 Write(main.zig), Write(main.zig), Read(main.zig), Bash(cat main.zig)
```

Eventually it got the program working but with a memory leak. I wanted to check if it can fix that I gave it the log and it eventually managed to fix it (after 10.9 mins and 35 tool calls). It used the Zig's arena allocator and changed parts of the code. The leak was fixed. 

A few lessons here 
1. If the model doesn't have training data related to your domain or task you are going to see a massive capability drop. 
2. You can mitigate this drop by anticipating the issues (e.g. in this case it needed to look up all the API changes so if you put them in context that would prevent ~15 tool calls and quite a bit of time)
3. Its tricky to distinguish between "capability" and "knowledge". The model was eventually able to produce a working example but it took it much longer so the capability was there. 
4. Giving right tools to expose all the error logs would help the model. 
