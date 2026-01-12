#!/usr/bin/env python3
"""
Condensed replay of Terminalizer sessions.
Extracts model messages and tool calls from .yml recordings.
Supports both nanocode and Claude Code output formats.

Usage: python replay.py <session.yml> [session2.yml ...]
       python replay.py *.yml
       python replay.py session.yml --split "error pattern"
"""

import yaml
import re
import sys
from pathlib import Path
from collections import Counter


def load_records(filepath: str) -> tuple[list, dict]:
    """Load raw records from a Terminalizer YML file."""
    with open(filepath, 'r') as f:
        data = yaml.safe_load(f)
    return data.get('records', []), data.get('config', {})


def detect_format(records: list) -> str:
    """Detect if this is nanocode or Claude Code format."""
    # Check more records and count occurrences
    nanocode_count = 0
    claude_code_count = 0

    for r in records[:500]:  # Check first 500 records
        c = r.get('content', '')
        if '\x1b[36m⏺' in c:  # Cyan = nanocode
            nanocode_count += 1
        if '\x1b[97m⏺' in c:  # Bright white = Claude Code
            claude_code_count += 1
        if 'Claude Code v' in c:
            claude_code_count += 10  # Strong signal

    if claude_code_count > nanocode_count:
        return 'claude-code'
    elif nanocode_count > 0:
        return 'nanocode'

    # Fallback: check for Claude Code markers anywhere
    for r in records:
        c = r.get('content', '')
        if '\x1b[97m⏺' in c or 'Claude Code v' in c:
            return 'claude-code'

    return 'nanocode'  # Default


def extract_tool_arg(content: str, tool_name: str) -> str:
    """Extract the argument/command from a tool call."""
    # Pattern: ToolName\x1b[0m(\x1b[2m...argument...\x1b[0m) or ToolName(argument)
    # Clean ANSI codes first for easier matching
    clean = re.sub(r'\x1b\[[0-9;]*m', '', content)
    clean = re.sub(r'\x1b\][^\x07]*\x07', '', clean)  # Remove OSC sequences

    # Find the tool and its argument
    match = re.search(rf'{tool_name}\(([^)]+)\)', clean)
    if match:
        arg = match.group(1).strip()
        # For Bash, extract just the command name or a short summary
        if tool_name == 'Bash':
            # Get first command word(s)
            arg = re.sub(r'^cd [^ ]+ && ', '', arg)  # Remove cd prefix
            arg = re.sub(r'^cd [^ ]+ ; ', '', arg)
            words = arg.split()
            if words:
                cmd = words[0].split('/')[-1]  # Get basename
                if len(words) > 1 and len(cmd) < 10:
                    # Add first arg if command is short
                    arg2 = words[1].split('/')[-1][:15]
                    return f"{cmd} {arg2}"
                return cmd[:20]
        elif tool_name in ('Read', 'Write', 'Edit'):
            # Show filename
            return arg.split('/')[-1][:25]
        elif tool_name == 'Glob':
            return arg[:25]
        else:
            return arg[:20]
    return ''


def format_tool(tool_name: str, tool_arg: str) -> str:
    """Format tool name with optional argument."""
    if tool_arg:
        return f"{tool_name}({tool_arg})"
    return tool_name


def extract_events_nanocode(records: list) -> tuple[list, float]:
    """Extract events from nanocode format."""
    events = []
    total_delay = 0

    for r in records:
        content = r.get('content', '')
        total_delay += r.get('delay', 0)

        # Model text (cyan ⏺)
        if '\x1b[36m⏺' in content:
            match = re.search(
                r'\x1b\[36m⏺\x1b\[0m\s*(.+?)(?:\r?\n\r?\n|\x1b\[32m|$)',
                content,
                re.DOTALL
            )
            if match:
                text = match.group(1)
                text = re.sub(r'\x1b\[[0-9;]*m', '', text)
                text = re.sub(r'[\r\n]+', ' ', text).strip()
                if text and len(text) > 3:
                    events.append(('model', text))

        # Tool calls (green ⏺)
        for match in re.finditer(r'\x1b\[32m⏺ (\w+)', content):
            tool_name = match.group(1)
            tool_arg = extract_tool_arg(content, tool_name)
            events.append(('tool', format_tool(tool_name, tool_arg)))

    return events, total_delay / 1000


def extract_events_claude_code(records: list) -> tuple[list, float]:
    """Extract events from Claude Code format."""
    events = []
    total_delay = 0
    seen_tools = set()  # Dedupe due to terminal redraws
    last_model_msg = None

    for r in records:
        content = r.get('content', '')
        total_delay += r.get('delay', 0)

        # Model text (bright white ⏺ - code 97)
        if '\x1b[97m⏺' in content:
            match = re.search(
                r'\x1b\[97m⏺\x1b\[39m\s*(.+?)(?:\r?\n\r?\n|\x1b\[9[17]m|$)',
                content,
                re.DOTALL
            )
            if match:
                text = match.group(1)
                text = re.sub(r'\x1b\[[0-9;]*m', '', text)
                text = re.sub(r'\x1b\][^\x07]*\x07', '', text)  # Remove OSC sequences
                text = re.sub(r'[\r\n]+', ' ', text).strip()
                if text and len(text) > 3 and text != last_model_msg:
                    events.append(('model', text))
                    last_model_msg = text
                    seen_tools.clear()  # Reset tool dedup after each model msg

        # Tool calls (white ⏺ with bold tool name)
        match = re.search(r'\x1b\[37m⏺\x1b\[39m\s*\x1b\[1m(\w+)\x1b\[22m', content)
        if match:
            tool_name = match.group(1)
            tool_arg = extract_tool_arg(content, tool_name)
            tool_formatted = format_tool(tool_name, tool_arg)
            tool_key = f"{len(events)}:{tool_formatted}"  # Include position for dedup
            if tool_key not in seen_tools:
                events.append(('tool', tool_formatted))
                seen_tools.add(tool_key)

    return events, total_delay / 1000


def extract_events(records: list, fmt: str = None) -> tuple[list, float]:
    """Extract events, auto-detecting format if not specified."""
    if fmt is None:
        fmt = detect_format(records)

    if fmt == 'claude-code':
        return extract_events_claude_code(records)
    else:
        return extract_events_nanocode(records)


def parse_session(filepath: str) -> dict:
    """Parse a Terminalizer YML file and extract events."""
    records, config = load_records(filepath)
    fmt = detect_format(records)
    events, duration = extract_events(records, fmt)
    return {
        'events': events,
        'duration_sec': duration,
        'config': config,
        'format': fmt,
    }


def make_session(events: list, duration: float, fmt: str = 'nanocode') -> dict:
    """Create a session dict from events and duration."""
    return {
        'events': events,
        'duration_sec': duration,
        'config': {},
        'format': fmt,
    }


def print_replay(label: str, session: dict, show_header: bool = True):
    """Print a condensed replay of the session."""
    events = session['events']
    duration = session['duration_sec']
    fmt = session.get('format', 'nanocode')

    if show_header:
        print("═" * 60)
        fmt_label = f" [{fmt}]" if fmt else ""
        print(f"📼 {label}{fmt_label}")
        print("═" * 60)

    tool_buffer = []

    for evt_type, value in events:
        if evt_type == 'model':
            if tool_buffer:
                print(f"   └── 🔧 {', '.join(tool_buffer)}")
                tool_buffer = []
            print()
            display = value[:85] + ('...' if len(value) > 85 else '')
            print(f"\033[36m⏺\033[0m {display}")
        else:
            tool_buffer.append(value)

    if tool_buffer:
        print(f"   └── 🔧 {', '.join(tool_buffer)}")

    # Stats
    msgs = sum(1 for e in events if e[0] == 'model')
    tools = sum(1 for e in events if e[0] == 'tool')

    print()
    print("─" * 60)
    mins = duration / 60
    if mins >= 1:
        print(f"📊 {msgs} messages │ {tools} tool calls │ {mins:.1f} min")
    else:
        print(f"📊 {msgs} messages │ {tools} tool calls │ {duration:.0f} sec")

    return {'messages': msgs, 'tools': tools, 'duration': duration}


def print_tool_breakdown(session: dict):
    """Print breakdown of tool usage."""
    tools = [e[1] for e in session['events'] if e[0] == 'tool']
    if not tools:
        return

    # Group by base tool name (without arguments)
    base_counts = Counter()
    for tool in tools:
        base_name = tool.split('(')[0]
        base_counts[base_name] += 1

    print("\n📦 Tool breakdown:")
    for tool, count in base_counts.most_common():
        bar = "█" * min(count, 30)
        print(f"   {tool:8} {bar} {count}")


def find_split_index(records: list, pattern: str) -> int | None:
    """Find the index where the pattern first appears."""
    for i, r in enumerate(records):
        if pattern in r.get('content', ''):
            return i
    return None


def split_session(filepath: str, pattern: str):
    """Split a session at the given pattern and show comparison."""
    records, config = load_records(filepath)

    split_idx = find_split_index(records, pattern)
    if split_idx is None:
        print(f"Pattern '{pattern}' not found in {filepath}", file=sys.stderr)
        sys.exit(1)

    print(f"Found '{pattern[:40]}{'...' if len(pattern) > 40 else ''}' at record {split_idx}/{len(records)}")
    print()

    # Split records
    before_records = records[:split_idx]
    after_records = records[split_idx:]

    # Detect format for each part separately
    before_fmt = detect_format(before_records)
    after_fmt = detect_format(after_records)

    # Extract events for each part
    before_events, before_dur = extract_events(before_records, before_fmt)
    after_events, after_dur = extract_events(after_records, after_fmt)

    before_session = make_session(before_events, before_dur, before_fmt)
    after_session = make_session(after_events, after_dur, after_fmt)

    # Print both parts
    before_stats = print_replay(f"{Path(filepath).name} [BEFORE]", before_session)
    print_tool_breakdown(before_session)
    print()

    after_stats = print_replay(f"{Path(filepath).name} [AFTER]", after_session)
    print_tool_breakdown(after_session)
    print()

    # Comparison table
    print("═" * 60)
    print("📊 COMPARISON")
    print("═" * 60)
    print(f"{'':20} {'BEFORE':>12} {'AFTER':>12} {'DELTA':>12}")
    print("─" * 60)

    msg_delta = after_stats['messages'] - before_stats['messages']
    tool_delta = after_stats['tools'] - before_stats['tools']
    dur_delta = after_stats['duration'] - before_stats['duration']

    print(f"{'Messages':20} {before_stats['messages']:>12} {after_stats['messages']:>12} {msg_delta:>+12}")
    print(f"{'Tool calls':20} {before_stats['tools']:>12} {after_stats['tools']:>12} {tool_delta:>+12}")
    print(f"{'Duration':20} {before_stats['duration']/60:>11.1f}m {after_stats['duration']/60:>11.1f}m {dur_delta/60:>+11.1f}m")
    print("═" * 60)


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        print("\nOptions:")
        print("  --split \"pattern\"   Split session at pattern, show before/after stats")
        print("\nAvailable sessions:")
        for f in sorted(Path('.').glob('*.yml')):
            print(f"  - {f}")
        sys.exit(1)

    # Check for --split option
    if '--split' in sys.argv:
        split_idx = sys.argv.index('--split')
        if split_idx + 1 >= len(sys.argv):
            print("--split requires a pattern argument", file=sys.stderr)
            sys.exit(1)

        pattern = sys.argv[split_idx + 1]
        files = [f for i, f in enumerate(sys.argv[1:], 1)
                 if i != split_idx and i != split_idx + 1 and not f.startswith('-')]

        if not files:
            print("No input file specified", file=sys.stderr)
            sys.exit(1)

        split_session(files[0], pattern)
        return

    # Normal mode - process files
    files = [f for f in sys.argv[1:] if not f.startswith('-')]
    all_stats = []

    for filepath in files:
        if not Path(filepath).exists():
            print(f"File not found: {filepath}", file=sys.stderr)
            continue

        session = parse_session(filepath)
        stats = print_replay(Path(filepath).name, session)
        print_tool_breakdown(session)
        all_stats.append(stats)
        print()

    # Summary if multiple files
    if len(all_stats) > 1:
        print("═" * 60)
        print("📊 TOTAL SUMMARY")
        print("═" * 60)
        total_msgs = sum(s['messages'] for s in all_stats)
        total_tools = sum(s['tools'] for s in all_stats)
        total_dur = sum(s['duration'] for s in all_stats)
        print(f"   Sessions:  {len(all_stats)}")
        print(f"   Messages:  {total_msgs}")
        print(f"   Tools:     {total_tools}")
        print(f"   Duration:  {total_dur/60:.1f} min")


if __name__ == '__main__':
    main()
