# vize-fmt-bridge

English | [简体中文](README-zh.md)

Feed text from `stdin` to [Vize](https://vizejs.dev)'s formatter (`vize fmt`), then write the result
back to `stdout`.

Why this exists: *external formatters* in editors like Zed / VS Code only understand "stdin in,
stdout out", while `vize fmt` accepts only file paths or globs (rewriting files in place with `-w`)
and does not read stdin. This small program (a few tens of KB) creates a temporary file next to the
buffer, calls `vize fmt -w`, reads the content back, then deletes the file — translating
`.prettierrc` into Vize formatter arguments along the way.

Zero dependencies, std only.

## Install

One-liners (they download the release asset for your platform, install the binary, then wire it into
your Zed `settings.json` — detecting your existing `vize` binary and Zed config directory):

```bash
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.sh | bash
```

```powershell
# Windows
irm https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.ps1 | iex
# or: powershell -ExecutionPolicy Bypass -File .\install.ps1
# (the `irm | iex` form takes no arguments; use -File when you need -DryRun, -Prefix, ...)
```

The installer writes, without overwriting keys you already have (only paths are refreshed):

| Key | Value |
| --- | --- |
| `lsp.vue-language-server` | `vize lsp`, i.e. Vize replaces `@vue/language-server` |
| `languages.Vue.js` | `formatter: "language_server"` (Vize formats `.vue` itself) |
| `languages.TypeScript` / `TSX` / `JavaScript` | `formatter: { external: vize-fmt-bridge }` |

It backs up `settings.json` before writing and validates the result; `--dry-run` / `-DryRun` prints
the diff instead.

It also writes a `vize.path` file next to the binary holding the detected vize path — the bridge reads
it when neither `--exe` nor `$VIZE_PATH` is set, so formatting works even when `vize` is not on the
PATH the editor inherits. Useful flags:

| Flag (sh / ps1) | Meaning |
| --- | --- |
| `--version <tag>` / `-Version` | Pin a release (default `latest`) |
| `--prefix <dir>` / `-Prefix` | Install directory |
| `--vize <path>` / `-VizePath` | Explicit `vize` binary |
| `--settings <path>` / `-Settings` | Explicit Zed `settings.json` |
| `--from-file <path>` / `-FromFile` | Install a local build instead of downloading |
| `--no-config` / `-NoConfig` | Install the binary only |
| `--dry-run` / `-DryRun` | Print what would change |
| `--replace-eslint` / `-ReplaceEslint` | Also drop ESLint from `Vue.js` language servers |
| `--update` / `-Update` | Upgrade when a newer release exists (this is also the default behaviour) |
| `--force` / `-Force` | Reinstall even when the installed version already matches |
| `--check` / `-Check` | Print installed vs latest and exit |

Binaries are published per target with matching `.sha256` files, named after the release tag:
`vize-fmt-bridge-<tag>-{x86_64,aarch64}-unknown-linux-gnu.tar.gz`,
`vize-fmt-bridge-<tag>-{x86_64,aarch64}-apple-darwin.tar.gz`,
`vize-fmt-bridge-<tag>-x86_64-pc-windows-msvc.zip`
(e.g. `vize-fmt-bridge-v0.2.1-x86_64-pc-windows-msvc.zip`). The installers also accept the older
unversioned names, so releases published before v0.2.1 still install.

## Usage

```bash
# Recommended: derive the directory and extension from the buffer path (Zed's {buffer_path})
vize-fmt-bridge --path /path/to/file.ts < file.ts > out.ts

# Without a path, pass the extension manually
vize-fmt-bridge --ext tsx < in.tsx

# Pass vize arguments explicitly (overrides same-named entries derived from .prettierrc)
vize-fmt-bridge --path a.ts -- --tab-width=2 --semi=true

# Debug: print the final vize command line without actually formatting
vize-fmt-bridge --path a.ts --print-args
```

| Option | Description |
| --- | --- |
| `--path <file>` | Buffer path. Determines the temporary file's directory (config discovery) and extension |
| `--ext <ext>` | Extension when `--path` is absent; defaults to `ts` |
| `--exe <path>` | vize executable; defaults to `$VIZE_PATH` → the `vize.path` file next to this binary (written by the installers) → `vize` on PATH |
| `--no-prettierrc` | Don't read `.prettierrc*`; use Vize defaults only |
| `--print-args` | Only print the `vize fmt` arguments that would be executed |
| `--strict` | Exit with a non-zero code when vize fails (by default the input is echoed unchanged and exit 0) |
| `--keep-temp` | Keep the temporary file so you can see exactly what vize received |
| `-- <args...>` | Pass all remaining arguments through to `vize fmt` |
| `--tmpdir <dir>` | Where the scratch file goes (default: tmpfs on Linux, else the OS temp dir; `$VIZE_FMT_BRIDGE_TMPDIR` sets it globally) |
| `--timing` | Print per-phase timings (write / vize / read) to stderr |
| `--cache-ttl <secs>` | Reuse a formatting result for identical input this long (default 60, 0 disables) |
| `--no-cache` | Never read or write the result cache |
| `--cache-dir <dir>` | Where cached results live (default: `<scratch dir>/vize-fmt-cache`) |
| `-V`, `--version` | Print the bridge version |

## Behavior

- **The temporary file lives in the target file's directory** (named `vize-fmt-<pid>-<nanos>.<ext>`),
  so the `vue:` settings in `vite.config.*`, `tsconfig.json`, and ignore rules match those of the
  real file.
- **Failures pass input through**: if vize can't be found, vize errors, or the file can't be read
  back, the input is written to stdout unchanged with `exit 0`, so the editor never loses content;
  the reason goes to stderr. Only `--strict` turns failures into a non-zero exit code.
- Non-UTF-8 input is echoed back unchanged.
- No temporary file is left behind, whether formatting succeeds or fails (cleanup happens in `Drop`;
  calling `process::exit` early would skip destructors, which is why the exit code is a return value
  rather than a direct exit).

## Repeated formatting / "warm start"

`vize fmt` is a one-shot CLI: it has no stdin mode and no server mode (checked against the binary —
`vize fmt --help` offers no such flag), so nothing can be kept resident between formats. The only
resident thing Vize ships is `vize lsp`, and its `textDocument/formatting` covers `.vue` only — on a
`.ts` document it returns zero edits and on `.tsx` it emits edits that break the JSX.

What the bridge does instead: a **result cache**. A formatted result is reused, without launching
vize at all, when the binary identity, the arguments, the extension and the text are all identical,
for as long as the TTL allows:

* default TTL: **60 seconds** (`--cache-ttl <secs>`, `$VIZE_FMT_BRIDGE_CACHE_TTL`, `0` disables)
* the cache lives next to the scratch file, i.e. in **RAM on Linux** (tmpfs) and in the OS temp dir
  elsewhere; entries older than the TTL are pruned, and the directory is capped at ~256 entries
* `--no-cache` opts out entirely; `--cache-dir` relocates it

Measured here: a miss costs the usual ~280 ms (vize process), a hit ~0.2 ms plus process start, and
3 back-to-back formats of the same buffer took 197 ms instead of ~880 ms. Edits still miss — only
repeat formats of unchanged content are free.

## Where the scratch file goes

`vize fmt` only accepts a path — it has no stdin mode — so the text has to land in a file for the
duration of the call. It does **not** have to be the project directory: vize resolves project
configuration from the working directory (the buffer's directory is kept as `cwd`), so the scratch
file can live anywhere. The bridge picks the first writable location in this order:

1. `--tmpdir <dir>`
2. `$VIZE_FMT_BRIDGE_TMPDIR`
3. Linux: `/dev/shm`, then `$XDG_RUNTIME_DIR` (both tmpfs, i.e. RAM)
4. the OS temp dir
5. the buffer's own directory

On Linux this means the buffer never touches the disk at all. On Windows and macOS there is no
built-in RAM filesystem — point `--tmpdir` at a RAM disk (ImDisk on Windows, a `hdiutil` disk on
macOS) to get the same effect. Using a directory outside the project also keeps the editor's file
watcher from firing on every format.

Measured on this machine (NVMe, Zed → bridge → `vize fmt`, project on another volume):

| phase | cost |
| --- | --- |
| write scratch file | 0.5 – 0.8 ms |
| read scratch file back | ~0.1 ms |
| `vize fmt` process (spawn + config discovery + format) | 280 ms |

So the I/O is ~0.3 % of a call, and switching from the project directory to the OS temp dir cut the
end-to-end time from 170 ms to 140 ms per call — the rest is vize's own startup, which only a warm
server could remove. `--timing` prints the same breakdown for your machine.

## `.prettierrc` translation

Searches upward from the buffer directory for `.prettierrc`, `.prettierrc.json`, `.prettierrc.yaml`,
`.prettierrc.yml`, `.prettierrc.json5`, parses them as flat `key: value` (handles both JSON and
YAML), and maps them to Vize CLI arguments:

`singleQuote` `jsxSingleQuote` `semi` `useTabs` `bracketSpacing` `bracketSameLine`
`printWidth` `tabWidth` `quoteProps` `trailingComma` `arrowParens` `endOfLine`

Other keys (`plugins`, `overrides`, nested objects, etc.) are ignored.

Note that Vize's resolution of **duplicate arguments** is unreliable (in practice
`--no-semi --semi=true` still yields no-semi), so a key passed explicitly removes the same-named
entry derived from `.prettierrc` entirely, leaving only one copy.

## Zed configuration

```jsonc
"languages": {
  "TypeScript": {
    "formatter": {
      "external": {
        "command": "E:/Code/RS/vize-fmt-bridge/target/release/vize-fmt-bridge.exe",
        "arguments": ["--path", "{buffer_path}"],
      },
    },
  },
  // Same for TSX / JavaScript
}
```

`.vue` doesn't need it: Vize's language server provides `documentFormatting` itself, so
`"formatter": "language_server"` is enough.

## Build and test

```bash
cargo build --release   # target/release/vize-fmt-bridge.exe
cargo test              # .prettierrc parsing / argument merging / kebab conversion
```
