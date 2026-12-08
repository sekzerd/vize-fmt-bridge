# vize-fmt-bridge

[English](README.md) | 简体中文

把 `stdin` 的文本交给 [Vize](https://vizejs.dev) 的格式化器（`vize fmt`），再把结果写回 `stdout`。

存在的理由：Zed / VS Code 这类编辑器的 *external formatter* 只认“stdin 进、stdout 出”，而
`vize fmt` 只接受文件路径或 glob（`-w` 原地改写），且不读 stdin。这个几十 KB 的小程序在缓冲区
同一目录下建一个临时文件、调用 `vize fmt -w`、读回内容后删掉它，中间还顺手把 `.prettierrc`
翻译成 Vize 的格式化参数。

零依赖，只用 std。

## 安装

一键脚本会下载对应平台的 release 资产、装好二进制，并自动找到你机器上的 `vize` 和 Zed
配置目录，改好 `settings.json`：

```bash
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.sh | bash
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File .\install.ps1
# 或：irm https://raw.githubusercontent.com/sekzerd/vize-fmt-bridge/main/install.ps1 | iex
```

写入的内容（已存在的同名键不会被覆盖，只同步路径）：

| 键 | 值 |
| --- | --- |
| `lsp.vue-language-server` | `vize lsp`，即用 Vize 顶替 `@vue/language-server` |
| `languages.Vue.js` | `formatter: "language_server"`（`.vue` 由 Vize 自己格式化） |
| `languages.TypeScript` / `TSX` / `JavaScript` | `formatter: { external: vize-fmt-bridge }` |

写入前自动备份 `settings.json`，写入后校验 JSON；`--dry-run` / `-DryRun` 只预览不落盘。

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

发布资产命名（每个都带 `.sha256`）：
`vize-fmt-bridge-{x86_64,aarch64}-unknown-linux-gnu.tar.gz`、
`vize-fmt-bridge-{x86_64,aarch64}-apple-darwin.tar.gz`、
`vize-fmt-bridge-x86_64-pc-windows-msvc.zip`。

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
| `--path <file>` | 缓冲区路径。用它决定临时文件的目录（配置发现）和扩展名 |
| `--ext <ext>` | 没有 `--path` 时指定扩展名，默认 `ts` |
| `--exe <path>` | vize 可执行文件；默认 `$VIZE_PATH` → PATH 里的 `vize` → `D:\SDK\vize\vize.exe` |
| `--no-prettierrc` | 不读 `.prettierrc*`，只用 Vize 默认值 |
| `--print-args` | 只打印将执行的 `vize fmt` 参数 |
| `--strict` | vize 失败时以非零码退出（默认原样回吐输入、exit 0） |
| `--keep-temp` | 保留临时文件，方便看 vize 到底拿到了什么 |
| `-- <args...>` | 其余参数原样透传给 `vize fmt` |

## 行为约定

- **临时文件放在目标文件同目录**（名字 `vize-fmt-<pid>-<nanos>.<ext>`），这样 `vite.config.*`
  的 `vue:` 设置、`tsconfig.json`、忽略规则跟真实文件一致。
- **失败即透传**：找不到 vize、vize 报错、读回失败，都把输入原样写到 stdout 并 `exit 0`，
  编辑器不会丢内容；原因打到 stderr。`--strict` 才会让失败变成非零退出码。
- 非 UTF-8 输入原样回吐。
- 成功/失败都不留临时文件（`Drop` 里清理；提前 `process::exit` 会跳过析构，所以退出码是
  返回值而不是直接 exit）。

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
