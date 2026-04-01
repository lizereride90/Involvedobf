#!/usr/bin/env sh
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
BASE_DIR="$SCRIPT_DIR"
PY_TOOL="$BASE_DIR/involvedfucator.py"
WRAPPER="$BASE_DIR/involvedfucator"
VENDOR_DIR="$BASE_DIR/vendor"
LAUFUSCATOR_DIR="$VENDOR_DIR/laufuscator"
LAUFUSCATOR_REPO="https://github.com/TheRemyyy/laufuscator.git"

log() {
    printf '%s\n' "$*"
}

need_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        log "Error: required command not found: $1"
        exit 1
    fi
}

copy_tree_missing() {
    src_root="$1"
    dst_root="$2"

    mkdir -p "$dst_root"
    (
        cd "$src_root"
        find . -mindepth 1 -print
    ) | while IFS= read -r rel; do
        src="$src_root/$rel"
        dst="$dst_root/$rel"
        if [ -d "$src" ]; then
            if [ ! -d "$dst" ]; then
                mkdir -p "$dst"
            fi
        elif [ -f "$src" ]; then
            if [ -e "$dst" ]; then
                log "skip existing: $dst"
            else
                mkdir -p "$(dirname "$dst")"
                cp "$src" "$dst"
                log "added: $dst"
            fi
        fi
    done
}

ensure_wrapper() {
    if [ -f "$WRAPPER" ]; then
        log "skip existing: $WRAPPER"
        return
    fi

    cat > "$WRAPPER" << 'EOF_WRAPPER'
#!/usr/bin/env sh
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$SCRIPT_DIR/involvedfucator.py" "$@"
EOF_WRAPPER
    chmod +x "$WRAPPER" || true
    log "added: $WRAPPER"
}

ensure_python_tool() {
    if [ -f "$PY_TOOL" ]; then
        log "skip existing: $PY_TOOL"
        return
    fi

    cat > "$PY_TOOL" << 'EOF_PY'
#!/usr/bin/env python3
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

TOOL_NAME = "involvedfucator"
DEFAULT_LUA_BIN = "lua5.4"

SHORT_STRING_RE = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'')
CONCAT_LITERALS_RE = re.compile(
    r'(?P<a>"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')\s*\.\.\s*(?P<b>"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')'
)
ESCAPE_MAP = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}
BLOCK_DEDENT_STARTS = ("end", "until", "else", "elseif")


class ToolError(RuntimeError):
    pass


def _decode_lua_short_string(literal: str) -> str:
    body = literal[1:-1]
    out: list[str] = []
    i = 0
    n = len(body)
    while i < n:
        ch = body[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        i += 1
        if i >= n:
            out.append("\\")
            break
        esc = body[i]
        if esc in ESCAPE_MAP:
            out.append(ESCAPE_MAP[esc])
            i += 1
            continue
        if esc.isdigit():
            j = i
            while j < n and body[j].isdigit() and j < i + 3:
                j += 1
            out.append(chr(int(body[i:j]) % 256))
            i = j
            continue
        out.append(esc)
        i += 1
    return "".join(out)


def _encode_lua_short_string(content: str, quote: str = '"') -> str:
    buf: list[str] = []
    for ch in content:
        code = ord(ch)
        if ch == quote or ch == "\\":
            buf.append("\\" + ch)
        elif ch == "\n":
            buf.append("\\n")
        elif ch == "\r":
            buf.append("\\r")
        elif ch == "\t":
            buf.append("\\t")
        elif 32 <= code <= 126:
            buf.append(ch)
        else:
            buf.append(f"\\{code:03d}")
    return quote + "".join(buf) + quote


def decode_escaped_literals(source: str) -> str:
    def repl(match: re.Match[str]) -> str:
        lit = match.group(0)
        return _encode_lua_short_string(_decode_lua_short_string(lit), quote=lit[0])

    return SHORT_STRING_RE.sub(repl, source)


def fold_string_literal_concats(source: str) -> str:
    current = source
    for _ in range(1000):
        changed = False

        def repl(match: re.Match[str]) -> str:
            nonlocal changed
            changed = True
            left = match.group("a")
            right = match.group("b")
            q = left[0]
            merged = _decode_lua_short_string(left) + _decode_lua_short_string(right)
            return _encode_lua_short_string(merged, quote=q)

        current = CONCAT_LITERALS_RE.sub(repl, current)
        if not changed:
            break
    return current


def _strip_line_comment(line: str) -> str:
    in_quote = None
    esc = False
    i = 0
    while i < len(line):
        c = line[i]
        if in_quote:
            if esc:
                esc = False
            elif c == "\\":
                esc = True
            elif c == in_quote:
                in_quote = None
        else:
            if c in ("'", '"'):
                in_quote = c
            elif c == "-" and i + 1 < len(line) and line[i + 1] == "-":
                return line[:i]
        i += 1
    return line


def _starts_with_dedent_token(s: str) -> bool:
    for token in BLOCK_DEDENT_STARTS:
        if s == token or s.startswith(token + " "):
            return True
    return False


def _line_opens_block(code_line: str, stripped: str) -> bool:
    if not stripped:
        return False
    if stripped.startswith(("local function ", "function ")):
        return True
    if stripped.startswith(("if ", "elseif ", "while ", "for ")) and (
        re.search(r"\bthen\b", stripped) or re.search(r"\bdo\b", stripped)
    ):
        return not re.search(r"\bend\s*$", stripped)
    if stripped == "repeat" or stripped.startswith("repeat "):
        return True
    if stripped == "do" or stripped.startswith("do "):
        return True
    if stripped == "else" or stripped.startswith("else "):
        return True
    if re.search(r"\bthen\s*$", code_line) or re.search(r"\bdo\s*$", code_line):
        return True
    return False


def simple_pretty_lua(source: str) -> str:
    lines = source.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: list[str] = []
    level = 0
    blank = 0
    for raw in lines:
        stripped = raw.strip()
        if not stripped:
            if blank == 0:
                out.append("")
            blank += 1
            continue
        blank = 0
        code = _strip_line_comment(stripped).strip()
        if _starts_with_dedent_token(code):
            level = max(0, level - 1)
        out.append(("    " * level) + stripped)
        if _line_opens_block(code, stripped):
            level += 1
    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out) + "\n"


def run_obf(args: argparse.Namespace) -> int:
    in_file = Path(args.input).expanduser().resolve()
    out_file = Path(args.output).expanduser().resolve()
    laufuscator_dir = Path(args.laufuscator_dir).expanduser().resolve()
    script = laufuscator_dir / "src" / "obfuscator.lua"
    cfg = Path(args.config).expanduser().resolve() if args.config else laufuscator_dir / "config" / "config.json"

    if not in_file.is_file():
        raise ToolError(f"Input file not found: {in_file}")
    if not script.is_file():
        raise ToolError(f"Could not find laufuscator entrypoint: {script}")
    if not cfg.is_file():
        cfg = None

    out_file.parent.mkdir(parents=True, exist_ok=True)
    cmd = [args.lua_bin, str(script)]
    if cfg:
        cmd.extend(["-c", str(cfg)])
    if args.quiet:
        cmd.append("--quiet")
    cmd.extend([str(in_file), str(out_file)])

    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    except FileNotFoundError as exc:
        raise ToolError(
            f"Lua interpreter not found: {args.lua_bin}\n"
            "Install Lua 5.4+ and pass it with --lua-bin, e.g. --lua-bin lua5.4."
        ) from exc

    if proc.returncode != 0:
        detail = "\n".join(x for x in [(proc.stdout or "").strip(), (proc.stderr or "").strip()] if x)
        if not detail:
            detail = "laufuscator failed without output"
        if "near '~'" in detail or 'near "~"' in detail:
            detail += "\nHint: laufuscator requires Lua 5.4+."
        raise ToolError(detail)

    if proc.stdout and not args.quiet:
        print(proc.stdout.strip())
    if proc.stderr and not args.quiet:
        print(proc.stderr.strip(), file=sys.stderr)
    return 0


def run_deobf(args: argparse.Namespace) -> int:
    in_file = Path(args.input).expanduser().resolve()
    out_file = Path(args.output).expanduser().resolve()
    if not in_file.is_file():
        raise ToolError(f"Input file not found: {in_file}")
    text = in_file.read_text(encoding="utf-8", errors="replace")
    text = decode_escaped_literals(text)
    if args.aggressive:
        text = fold_string_literal_concats(text)
    out_file.parent.mkdir(parents=True, exist_ok=True)
    out_file.write_text(simple_pretty_lua(text), encoding="utf-8")
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog=TOOL_NAME)
    sub = p.add_subparsers(dest="cmd", required=True)

    obf = sub.add_parser("obf")
    obf.add_argument("input")
    obf.add_argument("output")
    obf.add_argument("--laufuscator-dir", required=True)
    obf.add_argument("--config")
    obf.add_argument("--lua-bin", default=DEFAULT_LUA_BIN)
    obf.add_argument("--quiet", action="store_true")
    obf.set_defaults(handler=run_obf)

    deobf = sub.add_parser("deobf")
    deobf.add_argument("input")
    deobf.add_argument("output")
    deobf.add_argument("--aggressive", action="store_true")
    deobf.set_defaults(handler=run_deobf)

    args = p.parse_args(argv)
    return args.handler(args)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ToolError as exc:
        print(f"{TOOL_NAME}: error: {exc}", file=sys.stderr)
        raise SystemExit(1)
EOF_PY
    chmod +x "$PY_TOOL" || true
    log "added: $PY_TOOL"
}

ensure_laufuscator() {
    if [ -f "$LAUFUSCATOR_DIR/src/obfuscator.lua" ] && [ -f "$LAUFUSCATOR_DIR/config/config.json" ]; then
        log "skip existing: $LAUFUSCATOR_DIR"
        return
    fi

    need_cmd git
    mkdir -p "$VENDOR_DIR"

    tmp_clone="$(mktemp -d /tmp/involvedfucator_laufuscator.XXXXXX)"
    cleanup_tmp() {
        rm -rf "$tmp_clone"
    }
    trap cleanup_tmp EXIT INT TERM

    log "cloning laufuscator..."
    git clone --depth 1 "$LAUFUSCATOR_REPO" "$tmp_clone"

    if [ ! -d "$LAUFUSCATOR_DIR" ]; then
        mkdir -p "$LAUFUSCATOR_DIR"
    fi

    copy_tree_missing "$tmp_clone/src" "$LAUFUSCATOR_DIR/src"
    copy_tree_missing "$tmp_clone/config" "$LAUFUSCATOR_DIR/config"

    if [ ! -f "$LAUFUSCATOR_DIR/README.md" ]; then
        cp "$tmp_clone/README.md" "$LAUFUSCATOR_DIR/README.md"
        log "added: $LAUFUSCATOR_DIR/README.md"
    else
        log "skip existing: $LAUFUSCATOR_DIR/README.md"
    fi

    if [ ! -f "$LAUFUSCATOR_DIR/LICENSE" ]; then
        cp "$tmp_clone/LICENSE" "$LAUFUSCATOR_DIR/LICENSE"
        log "added: $LAUFUSCATOR_DIR/LICENSE"
    else
        log "skip existing: $LAUFUSCATOR_DIR/LICENSE"
    fi

    cleanup_tmp
    trap - EXIT INT TERM
}

choose_input_file() {
    while :; do
        printf 'Enter input Lua file path: '
        IFS= read -r INPUT_FILE || exit 1
        if [ -z "$INPUT_FILE" ]; then
            log "Path cannot be empty."
            continue
        fi
        if [ -f "$INPUT_FILE" ]; then
            return
        fi
        log "File not found: $INPUT_FILE"
    done
}

choose_mode() {
    while :; do
        printf 'Choose mode (obf/deobf): '
        IFS= read -r MODE || exit 1
        case "$MODE" in
            obf|OBF|Obf) MODE="obf"; return ;;
            deobf|DEOBF|Deobf) MODE="deobf"; return ;;
            *) log "Invalid mode. Type obf or deobf." ;;
        esac
    done
}

pick_output_path() {
    input_path="$1"
    mode="$2"
    input_dir="$(dirname "$input_path")"
    input_name="$(basename "$input_path")"
    base="${input_name%.*}"
    ext="${input_name##*.}"
    if [ "$ext" = "$input_name" ]; then
        ext="lua"
    fi

    suffix="_deobf"
    if [ "$mode" = "obf" ]; then
        suffix="_obf"
    fi

    candidate="$input_dir/${base}${suffix}.${ext}"
    if [ ! -e "$candidate" ]; then
        OUTPUT_FILE="$candidate"
        return
    fi

    idx=1
    while :; do
        candidate="$input_dir/${base}${suffix}_${idx}.${ext}"
        if [ ! -e "$candidate" ]; then
            OUTPUT_FILE="$candidate"
            return
        fi
        idx=$((idx + 1))
    done
}

choose_lua_bin() {
    if command -v lua5.4 >/dev/null 2>&1; then
        LUA_BIN="lua5.4"
        return
    fi
    if command -v lua >/dev/null 2>&1; then
        LUA_BIN="lua"
        log "Warning: lua5.4 not found, using lua. laufuscator may fail unless this is Lua 5.4+."
        return
    fi
    log "Error: no Lua interpreter found. Install Lua 5.4+."
    exit 1
}

run_tool() {
    mode="$1"
    input="$2"
    output="$3"
    need_cmd python3

    if [ "$mode" = "obf" ]; then
        choose_lua_bin
        python3 "$PY_TOOL" obf "$input" "$output" \
            --laufuscator-dir "$LAUFUSCATOR_DIR" \
            --lua-bin "$LUA_BIN"
    else
        python3 "$PY_TOOL" deobf "$input" "$output" --aggressive
    fi
}

main() {
    log "=== involvedfucator bootstrap ==="
    mkdir -p "$BASE_DIR" "$VENDOR_DIR"
    ensure_wrapper
    ensure_python_tool
    ensure_laufuscator

    choose_input_file
    choose_mode
    pick_output_path "$INPUT_FILE" "$MODE"

    log "Input:  $INPUT_FILE"
    log "Mode:   $MODE"
    log "Output: $OUTPUT_FILE"

    run_tool "$MODE" "$INPUT_FILE" "$OUTPUT_FILE"
    log "Done: $OUTPUT_FILE"
}

main "$@"
