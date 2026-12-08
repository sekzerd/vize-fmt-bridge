# vize-fmt-bridge

[English](README.md) | 简体中文

[Vize](https://vizejs.dev) 的fmt桥接，用于Zed / Vscode

存在的理由：Zed / VS Code 这类编辑器的 *external formatter* 只认“stdin 进、stdout 出”，而
`vize fmt` 只接受文件路径或 glob（`-w` 原地改写），且不读 stdin。这个几十 KB 的小程序在缓冲区
同一目录下建一个临时文件、调用 `vize fmt -w`、读回内容后删掉它，中间还顺手把 `.prettierrc`
翻译成 Vize 的格式化参数。

零依赖。

## 安装

一键脚本下载对应平台的 release 、编译程序，并安装到 `vize` 和 Zed
配置目录，改好 `settings.json`：

```bash
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.sh | bash
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File .\install.ps1
# 或：irm https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.ps1 | iex
#（这种方式没法传参数；要用 -DryRun / -Prefix 等请用上面的 -File 形式）
```

写入的内容（已存在的同名键不会被覆盖，只同步路径）：

| 键 | 值 |
| --- | --- |
| `lsp.vue-language-server` | `vize lsp`，即用 Vize 顶替 `@vue/language-server` |
| `languages.Vue.js` | `formatter: "language_server"`（`.vue` 由 Vize 自己格式化） |
| `languages.TypeScript` / `TSX` / `JavaScript` | `formatter: { external: vize-fmt-bridge }` |

写入前自动备份 `settings.json`，写入后校验 JSON；`--dry-run` / `-DryRun` 只预览不落盘。

同时会在二进制旁边写一个 `vize.path`，内容就是探测到的 vize 路径——bridge 在没有 `--exe` / `$VIZE_PATH` 时读它，所以即使用户的 PATH 里没有 `vize`，Zed 拉起的格式化也能找到正确的 vize。

常用参数：

| 参数（sh / ps1） | 含义 |
| --- | --- |
| `--version <tag>` / `-Version` | 指定版本（默认 latest） |
| `--prefix <dir>` / `-Prefix` | 安装目录 |
| `--vize <path>` / `-VizePath` | 指定 vize 可执行文件 |
| `--settings <path>` / `-Settings` | 指定 Zed settings.json |
| `--from-file <path>` / `-FromFile` | 用本地编译产物代替下载 |
| `--no-config` / `-NoConfig` | 只装二进制 |
| `--dry-run` / `-DryRun` | 只打印改动 |
| `--replace-eslint` / `-ReplaceEslint` | 顺带给 `Vue.js` 关掉 ESLint |
| `--update` / `-Update` | 有新版本才升级（这本来也是默认行为） |
| `--force` / `-Force` | 版本相同也强制重装 |
| `--check` / `-Check` | 只打印已装版本与最新版本 |

发布资产命名（每个都带 `.sha256`，版本取自 tag）：
`vize-fmt-bridge-<tag>-{x86_64,aarch64}-unknown-linux-gnu.tar.gz`、
`vize-fmt-bridge-<tag>-{x86_64,aarch64}-apple-darwin.tar.gz`、
`vize-fmt-bridge-<tag>-x86_64-pc-windows-msvc.zip`
（例如 `vize-fmt-bridge-v0.2.1-x86_64-pc-windows-msvc.zip`）。安装脚本同时兼容旧的不带版本的名字，
所以 v0.2.1 之前的 release 依然能装。

## 用法

```bash
# 推荐：由缓冲区路径推导目录和扩展名（Zed 的 {buffer_path}）
vize-fmt-bridge --path /path/to/file.ts < file.ts > out.ts

# 没有路径时手动给扩展名
vize-fmt-bridge --ext tsx < in.tsx

# 显式传 vize 的参数（覆盖 .prettierrc 推导出来的同名项）
vize-fmt-bridge --path a.ts -- --tab-width=2 --semi=true

# 调试：看最终执行的 vize 命令行，不做实际格式化
vize-fmt-bridge --path a.ts --print-args
```

| 参数 | 说明 |
| --- | --- |
| `--path <file>` | 缓冲区路径。它的目录作为 `cwd` 决定配置发现，扩展名决定 vize 走哪个格式化器 |
| `--ext <ext>` | 没有 `--path` 时指定扩展名，默认 `ts` |
| `--exe <path>` | vize 可执行文件；默认 `$VIZE_PATH` → 二进制旁边的 `vize.path`（安装脚本写入）→ PATH 里的 `vize` |
| `--no-prettierrc` | 不读 `.prettierrc*`，只用 Vize 默认值 |
| `--print-args` | 只打印将执行的 `vize fmt` 参数 |
| `--strict` | vize 失败时以非零码退出（默认原样回吐输入、exit 0） |
| `--keep-temp` | 保留临时文件，方便看 vize 到底拿到了什么 |
| `-- <args...>` | 其余参数原样透传给 `vize fmt` |
| `--tmpdir <dir>` | 临时文件放哪（默认 Linux 用 tmpfs，其余平台用系统临时目录；`$VIZE_FMT_BRIDGE_TMPDIR` 可全局设置） |
| `--timing` | 把各阶段耗时（写 / vize / 读）打到 stderr |
| `--cache-ttl <sec>` | 相同输入在这么多秒内直接复用结果（默认 60，0 关闭） |
| `--no-cache` | 完全不读写结果缓存 |
| `--cache-dir <dir>` | 缓存目录（默认 `<临时文件目录>/vize-fmt-cache`） |
| `-V`, `--version` | 打印 bridge 版本 |

## 行为约定

- **临时文件放在目标文件同目录**（名字 `vize-fmt-<pid>-<nanos>.<ext>`），这样 `vite.config.*`
  的 `vue:` 设置、`tsconfig.json`、忽略规则跟真实文件一致。
- **失败即透传**：找不到 vize、vize 报错、读回失败，都把输入原样写到 stdout 并 `exit 0`，
  编辑器不会丢内容；原因打到 stderr。`--strict` 才会让失败变成非零退出码。
- 非 UTF-8 输入原样回吐。
- 成功/失败都不留临时文件（`Drop` 里清理；提前 `process::exit` 会跳过析构，所以退出码是
  返回值而不是直接 exit）。

## 重复格式化 / “热启动”

`vize fmt` 是一次性 CLI：没有 stdin 模式，也没有常驻/服务模式（查过二进制，`vize fmt --help` 里没有这类开关），
所以两次格式化之间没有任何进程可以“保活”。Vize 唯一常驻的是 `vize lsp`，而它的 `textDocument/formatting`
只覆盖 `.vue`——对 `.ts` 返回 0 个 edit，对 `.tsx` 返回的 edit 会把 JSX 拆坏。

本工具的做法是**结果缓存**：当 vize 可执行文件本身、参数、扩展名、文本全部一致时，直接复用上次的结果，
完全不启动 vize。有效期就是 TTL：

* 默认 **60 秒**（`--cache-ttl <秒>`、`$VIZE_FMT_BRIDGE_CACHE_TTL`，`0` 关闭）
* 缓存与临时文件同目录，Linux 上落在 **tmpfs（内存）**，其它平台在系统临时目录；过期条目会被清理，
  目录上限约 256 条
* `--no-cache` 完全关闭，`--cache-dir` 换位置

本机实测：未命中约 280 ms（启动 vize），命中只有进程启动的 ~0.2 ms 级别；连续 3 次格式化同一份内容
从 ~880 ms 降到 197 ms。文本一改就必然未命中，所以只有“内容没变的重复格式化”是免费的。

## 临时文件放在哪

`vize fmt` 只接受路径（没有 stdin 模式），所以文本必须落成文件；但**不必落在项目目录**——vize 是按
工作目录找项目配置的（本工具始终把缓冲区目录设为 `cwd`），临时文件可以放到任何地方。选择顺序：

1. `--tmpdir <dir>`
2. `$VIZE_FMT_BRIDGE_TMPDIR`
3. Linux：`/dev/shm`、`$XDG_RUNTIME_DIR`（都是 tmpfs，即内存盘）
4. 系统临时目录
5. 缓冲区所在目录

所以在 Linux 上数据完全不落硬盘；Windows/macOS 没有内置内存盘，把 `--tmpdir` 指到一个内存盘
（Windows 用 ImDisk，macOS 用 `hdiutil` 建 RAM disk）即可等价。把临时文件放到项目外还有一个好处：
编辑器的文件监视器不会被每次格式化触发。

本机实测（NVMe，Zed → bridge → `vize fmt`，项目在另一个卷上）：

| 阶段 | 耗时 |
| --- | --- |
| 写临时文件 | 0.5 – 0.8 ms |
| 读回临时文件 | ~0.1 ms |
| `vize fmt` 进程（启动 + 找配置 + 格式化） | 280 ms |

也就是说 I/O 只占一次调用的 ~0.3%；但把临时文件从项目目录换到系统临时目录，端到端仍然从
170 ms 降到 140 ms 每次——剩下的全是 vize 自身启动，只有常驻服务能省掉。`--timing` 可以在你的机器上
打出同样的分解。

## `.prettierrc` 翻译

从缓冲区目录逐级向上找 `.prettierrc`、`.prettierrc.json`、`.prettierrc.yaml`、
`.prettierrc.yml`、`.prettierrc.json5`，按扁平的 `key: value` 解析（JSON 与 YAML 通吃），
映射成 Vize 的 CLI 参数：

`singleQuote` `jsxSingleQuote` `semi` `useTabs` `bracketSpacing` `bracketSameLine`
`printWidth` `tabWidth` `quoteProps` `trailingComma` `arrowParens` `endOfLine`

其它键（`plugins`、`overrides`、嵌套对象等）忽略。

注意 Vize 对**重复参数**的取舍不可靠（实测 `--no-semi --semi=true` 结果仍是 no-semi），所以
显式传的键会把 `.prettierrc` 推导出来的同名项整条删掉，只留一份。

## Zed 配置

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
  // TSX / JavaScript 同理
}
```

`.vue` 不需要它：Vize 的语言服务本身提供 `documentFormatting`，用
`"formatter": "language_server"` 即可。

## 构建与测试

```bash
cargo build --release   # target/release/vize-fmt-bridge.exe
cargo test              # .prettierrc 解析 / 参数合并 / kebab 转换
```
