#!/usr/bin/env python3
"""involvedfucator - Lua obfuscation/deobfuscation helper.

Obfuscation is delegated to TheRemyyy/laufuscator.
Deobfuscation is best-effort and focuses on readability improvements.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

TOOL_NAME = "involvedfucator"
DEFAULT_LAUFUSCATOR_DIR = Path(__file__).resolve().parent / "vendor" / "laufuscator"
DEFAULT_LUA_BIN = "lua5.4"

SHORT_STRING_RE = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'')
CONCAT_LITERALS_RE = re.compile(
    r'(?P<a>"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')\s*\.\.\s*(?P<b>"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\')'
)

ESCAPE_MAP = {
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
    "\\": "\\",
    '"': '"',
    "'": "'",
}

BLOCK_DEDENT_STARTS = ("end", "until", "else", "elseif")


class InvolvedfucatorError(RuntimeError):
    pass


def _load_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        return path.read_text(encoding="latin-1")


def _write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _decode_lua_short_string(literal: str) -> str:
    quote = literal[0]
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
            try:
                out.append(chr(int(body[i:j]) % 256))
            except ValueError:
                out.append("\\" + body[i:j])
            i = j
            continue

        if esc == "x" and i + 2 < n and re.fullmatch(r"[0-9a-fA-F]{2}", body[i + 1 : i + 3]):
            out.append(chr(int(body[i + 1 : i + 3], 16)))
            i += 3
            continue

        if esc == "z":
            i += 1
            while i < n and body[i].isspace():
                i += 1
            continue

        out.append(esc)
        i += 1

    return "".join(out)


def _encode_lua_short_string(content: str, quote: str = '"') -> str:
    out: list[str] = []
    for ch in content:
        code = ord(ch)
        if ch == quote or ch == "\\":
            out.append("\\" + ch)
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif 32 <= code <= 126:
            out.append(ch)
        else:
            out.append(f"\\{code:03d}")
    return quote + "".join(out) + quote


def decode_escaped_literals(source: str) -> str:
    def repl(match: re.Match[str]) -> str:
        literal = match.group(0)
        quote = literal[0]
        decoded = _decode_lua_short_string(literal)
        return _encode_lua_short_string(decoded, quote=quote)

    return SHORT_STRING_RE.sub(repl, source)


def fold_string_literal_concats(source: str, max_passes: int = 1000) -> str:
    current = source

    for _ in range(max_passes):
        changed = False

        def repl(match: re.Match[str]) -> str:
            nonlocal changed
            left = match.group("a")
            right = match.group("b")
            quote = left[0]
            merged = _decode_lua_short_string(left) + _decode_lua_short_string(right)
            changed = True
            return _encode_lua_short_string(merged, quote=quote)

        updated = CONCAT_LITERALS_RE.sub(repl, current)
        current = updated
        if not changed:
            break

    return current


def _strip_line_comment(line: str) -> str:
    in_quote = None
    escape = False
    i = 0
    while i < len(line):
        ch = line[i]
        if in_quote:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == in_quote:
                in_quote = None
        else:
            if ch in ("'", '"'):
                in_quote = ch
            elif ch == "-" and i + 1 < len(line) and line[i + 1] == "-":
                return line[:i]
        i += 1
    return line


def _starts_with_dedent_token(stripped: str) -> bool:
    for token in BLOCK_DEDENT_STARTS:
        if stripped == token or stripped.startswith(token + " "):
            return True
    return False


def _line_opens_block(code_line: str, stripped: str) -> bool:
    if not stripped:
        return False

    if stripped.startswith(("local function ", "function ")):
        return True

    if stripped == "repeat" or stripped.startswith("repeat "):
        return True

    if stripped == "do" or stripped.startswith("do "):
        return True

    if stripped.startswith(("if ", "elseif ", "while ", "for ")):
        if re.search(r"\bthen\b", stripped) or re.search(r"\bdo\b", stripped):
            if re.search(r"\bend\s*$", stripped):
                return False
            return True

    if stripped == "else" or stripped.startswith("else "):
        return True

    if re.search(r"\bthen\s*$", code_line):
        return True
    if re.search(r"\bdo\s*$", code_line):
        return True

    return False


def simple_lua_pretty(source: str, indent: str = "    ") -> str:
    lines = source.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: list[str] = []
    level = 0
    blank_streak = 0

    for raw in lines:
        stripped = raw.strip()
        if not stripped:
            if blank_streak == 0:
                out.append("")
            blank_streak += 1
            continue
        blank_streak = 0

        code_part = _strip_line_comment(stripped).strip()
        dedent_now = _starts_with_dedent_token(code_part)
        if dedent_now:
            level = max(0, level - 1)

        out.append(f"{indent * level}{stripped}")

        if _line_opens_block(code_part, stripped):
            level += 1

    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out) + "\n"


def deobfuscate_source(source: str, aggressive: bool = False) -> str:
    cleaned = decode_escaped_literals(source)
    if aggressive:
        cleaned = fold_string_literal_concats(cleaned)
    return simple_lua_pretty(cleaned)


def _resolve_laufuscator_paths(laufuscator_dir: Path, config_override: Path | None) -> tuple[Path, Path | None]:
    obf_script = laufuscator_dir / "src" / "obfuscator.lua"
    if not obf_script.is_file():
        raise InvolvedfucatorError(
            "Could not find laufuscator entrypoint at "
            f"{obf_script}. Set --laufuscator-dir to a valid clone of "
            "https://github.com/TheRemyyy/laufuscator."
        )

    if config_override:
        if not config_override.is_file():
            raise InvolvedfucatorError(f"Config file not found: {config_override}")
        return obf_script, config_override

    default_config = laufuscator_dir / "config" / "config.json"
    return obf_script, default_config if default_config.is_file() else None


def _run_obfuscation(args: argparse.Namespace) -> int:
    input_file = Path(args.input).expanduser().resolve()
    output_file = Path(args.output).expanduser().resolve()
    laufuscator_dir = Path(args.laufuscator_dir).expanduser().resolve()
    config_path = Path(args.config).expanduser().resolve() if args.config else None

    if not input_file.is_file():
        raise InvolvedfucatorError(f"Input file not found: {input_file}")

    obf_script, resolved_config = _resolve_laufuscator_paths(laufuscator_dir, config_path)
    output_file.parent.mkdir(parents=True, exist_ok=True)

    cmd = [args.lua_bin, str(obf_script)]
    if resolved_config:
        cmd.extend(["-c", str(resolved_config)])
    if args.quiet:
        cmd.append("--quiet")
    cmd.extend([str(input_file), str(output_file)])

    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    except FileNotFoundError as exc:
        raise InvolvedfucatorError(
            f"Lua interpreter not found: {args.lua_bin}\n"
            "Install Lua 5.4+ and pass it with --lua-bin, e.g. --lua-bin lua5.4."
        ) from exc

    if proc.returncode != 0:
        stderr = (proc.stderr or "").strip()
        stdout = (proc.stdout or "").strip()
        detail = "\n".join(x for x in [stdout, stderr] if x)
        if not detail:
            detail = "laufuscator failed without output"
        detail_lower = detail.lower()
        if "near '~'" in detail or 'near "~"' in detail or "expected near '~'" in detail_lower:
            detail += "\nHint: laufuscator requires Lua 5.4+."
        raise InvolvedfucatorError(detail)

    if proc.stdout and not args.quiet:
        print(proc.stdout.strip())
    if proc.stderr and not args.quiet:
        print(proc.stderr.strip(), file=sys.stderr)
    return 0


def _run_deobfuscation(args: argparse.Namespace) -> int:
    input_file = Path(args.input).expanduser().resolve()
    output_file = Path(args.output).expanduser().resolve()

    if not input_file.is_file():
        raise InvolvedfucatorError(f"Input file not found: {input_file}")

    source = _load_text(input_file)
    deobf = deobfuscate_source(source, aggressive=args.aggressive)
    _write_text(output_file, deobf)
    return 0


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog=TOOL_NAME,
        description=(
            "Lua obfuscation/deobfuscation helper. "
            "Obfuscation uses TheRemyyy/laufuscator."
        ),
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    obf = subparsers.add_parser("obf", help="Obfuscate Lua source using laufuscator.")
    obf.add_argument("input", help="Path to input Lua source file.")
    obf.add_argument("output", help="Path for obfuscated output file.")
    obf.add_argument(
        "--laufuscator-dir",
        default=str(DEFAULT_LAUFUSCATOR_DIR),
        help=f"Path to laufuscator root directory (default: {DEFAULT_LAUFUSCATOR_DIR}).",
    )
    obf.add_argument(
        "--config",
        help="Optional path to laufuscator JSON config file. Defaults to laufuscator/config/config.json.",
    )
    obf.add_argument(
        "--lua-bin",
        default=DEFAULT_LUA_BIN,
        help=f"Lua binary to execute laufuscator (default: {DEFAULT_LUA_BIN}).",
    )
    obf.add_argument("--quiet", action="store_true", help="Suppress laufuscator console output.")
    obf.set_defaults(handler=_run_obfuscation)

    deobf = subparsers.add_parser("deobf", help="Best-effort Lua source deobfuscation.")
    deobf.add_argument("input", help="Path to input Lua file.")
    deobf.add_argument("output", help="Path for deobfuscated output file.")
    deobf.add_argument(
        "--aggressive",
        action="store_true",
        help="Also fold adjacent string literal concatenations (higher risk).",
    )
    deobf.set_defaults(handler=_run_deobfuscation)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    return args.handler(args)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except InvolvedfucatorError as exc:
        print(f"{TOOL_NAME}: error: {exc}", file=sys.stderr)
        raise SystemExit(1)
