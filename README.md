# involvedfucator

`involvedfucator` is a Python CLI for Lua code obfuscation/deobfuscation.

- `obf`: uses [TheRemyyy/laufuscator](https://github.com/TheRemyyy/laufuscator) for obfuscation.
- `deobf`: best-effort source cleanup for readability (not guaranteed full reverse-engineering).

## Requirements

- Python 3.8+
- Lua 5.4+ for `obf` mode (laufuscator requirement)

## Structure

- `involvedfucator.py`: main Python CLI implementation.
- `involvedfucator`: executable wrapper script.
- `vendor/laufuscator`: vendored laufuscator source/config used by `obf`.

## Usage

### Interactive `.sh` bootstrap (new)

Use this if you want one script that:
- clones `laufuscator` when missing,
- adds missing tool files without overwriting existing ones,
- asks for input file path,
- asks for mode (`obf` or `deobf`),
- writes output next to input (`*_obf.lua` or `*_deobf.lua`).

```bash
sh /sdcard/lua_obf_tool/involvedfucator.sh
```

Note: this phone mount is `noexec` for `/sdcard`, so use `sh ...` form above instead of direct execute.

Run with wrapper:

```bash
cd /sdcard/lua_obf_tool
chmod +x involvedfucator
./involvedfucator --help
```

If your `/sdcard` mount is `noexec`, use:

```bash
sh /sdcard/lua_obf_tool/involvedfucator --help
```

Run directly with Python:

```bash
python3 /sdcard/lua_obf_tool/involvedfucator.py --help
```

### Obfuscate

```bash
./involvedfucator obf input.lua output_obf.lua
```

Optional flags:

```bash
./involvedfucator obf input.lua output_obf.lua \
  --lua-bin lua5.4 \
  --laufuscator-dir /path/to/laufuscator \
  --config /path/to/config.json \
  --quiet
```

### Deobfuscate (best effort)

```bash
./involvedfucator deobf input.lua output_deobf.lua
```

Aggressive mode (merges adjacent literal concatenations):

```bash
./involvedfucator deobf input.lua output_deobf.lua --aggressive
```

## Notes

- `deobf` improves readability by:
  - decoding escaped short string literals (like `"\097\098\099"`),
  - optionally folding adjacent literal concatenations,
  - applying simple Lua indentation formatting.
- For heavily virtualized/packed scripts, full deobfuscation may still require manual analysis.
