//! vize-fmt-bridge — feed text from stdin to `vize fmt`, then write the formatted result to stdout.
//!
//! Purpose: external formatters in editors like Zed only speak "stdin in, stdout out", while
//! `vize fmt` only accepts file paths/globs and rewrites files in place. This program creates a
//! temporary file in the buffer's directory, runs `vize fmt -w`, then reads the content back and
//! deletes the temporary file.
//!
//! Key behavior:
//!   * The temporary file lives in the **target file's directory**, so the `vue:` settings in
//!     `vite.config.*`, `tsconfig.json`, and ignore rules match those of the real file (vize looks
//!     up configuration from the cwd).
//!   * Any failure (vize not found, vize errors, file can't be read back) **echoes the input
//!     unchanged and exits 0**, so the editor never loses content; diagnostics go to stderr.
//!   * The exit code defaults to 0; `--strict` turns failures into a non-zero exit code (handy for
//!     tests/CI).
//!
//! Usage:
//!   vize-fmt-bridge --path {buffer_path}          # recommended: derive extension and directory from the buffer path
//!   vize-fmt-bridge --ext tsx                     # specify the extension manually when there is no path
//!   vize-fmt-bridge --path x.vue --exe D:/SDK/vize/vize.exe

use std::env;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// How long a formatted result stays reusable, in seconds (see `--cache-ttl`).
const DEFAULT_CACHE_TTL_SECS: u64 = 60;

#[derive(Default)]
struct Args {
    path: Option<PathBuf>,
    exe: Option<PathBuf>,
    ext: Option<String>,
    strict: bool,
    keep_temp: bool,
    /// Remaining arguments passed through to `vize fmt` unchanged (--single-quote, --no-semi, --print-width 120, ...)
    extra: Vec<String>,
    /// Do not derive arguments from .prettierrc*
    no_prettierrc: bool,
    /// Only print the vize arguments that would be executed (debug)
    print_args: bool,
    /// Directory for the scratch file (default: a RAM-backed dir when the OS has one, else the buffer dir)
    tmpdir: Option<PathBuf>,
    /// Print per-phase timings to stderr
    timing: bool,
    /// Result-cache TTL in seconds (default 60; 0 disables caching)
    cache_ttl: Option<u64>,
    /// Disable the result cache entirely
    no_cache: bool,
    /// Directory holding cached results (default: a subdirectory of the scratch dir)
    cache_dir: Option<PathBuf>,
}

fn usage() -> &'static str {
    "vize-fmt-bridge — stdin -> `vize fmt` -> stdout\n\n\
     OPTIONS:\n\
     \x20 --path <file>   buffer path; its extension and directory are used (best paired with Zed's {buffer_path})\n\
     \x20 --ext <ext>     extension to use when the buffer has no path (ts/tsx/jsx/js/vue/...)\n\
     \x20 --exe <path>    vize executable (defaults to $VIZE_PATH, then the vize.path file next to this\n\
     \x20                 binary, then `vize` on PATH)\n\
     \x20 --strict        exit with a non-zero code when vize fails (default: echo input unchanged and exit 0)\n\
     \x20 --keep-temp     keep the temporary file (debug)\n\
     \x20 --no-prettierrc ignore .prettierrc* and use only defaults + explicit arguments\n\
     \x20 --print-args    only print the vize arguments that would be executed and exit (debug)\n\
     \x20 --tmpdir <dir>  where the scratch file goes (default: tmpfs on Linux, else the OS temp dir;\n\
     \x20                 set $VIZE_FMT_BRIDGE_TMPDIR to change it globally)\n\
     \x20 --timing        print per-phase timings to stderr\n\
     \x20 --cache-ttl <s> reuse a formatting result for identical input this many seconds (default 60, 0 disables)\n\
     \x20 --no-cache      never read or write the result cache\n\
     \x20 --cache-dir <d> where cached results live (default: <scratch dir>/vize-fmt-cache)\n\
     \x20 -- <args...>    pass remaining arguments through to vize fmt, e.g. -- --single-quote --no-semi --print-width 120\n\
     \x20 -h, --help      show this help\n"
}

fn parse_args() -> Result<Args, String> {
    let mut a = Args::default();
    let mut it = env::args().skip(1);
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                print!("{}", usage());
                std::process::exit(0);
            }
            "-V" | "--version" => {
                println!("vize-fmt-bridge {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            "--path" => {
                a.path = Some(PathBuf::from(
                    it.next().ok_or("--path requires an argument")?,
                ));
            }
            "--exe" => {
                a.exe = Some(PathBuf::from(
                    it.next().ok_or("--exe requires an argument")?,
                ));
            }
            "--ext" => {
                a.ext = Some(
                    it.next()
                        .ok_or("--ext requires an argument")?
                        .trim_start_matches('.')
                        .to_string(),
                );
            }
            "--strict" => a.strict = true,
            "--keep-temp" => a.keep_temp = true,
            "--no-prettierrc" => a.no_prettierrc = true,
            "--print-args" => a.print_args = true,
            "--tmpdir" => {
                a.tmpdir = Some(PathBuf::from(
                    it.next().ok_or("--tmpdir requires an argument")?,
                ));
            }
            "--timing" => a.timing = true,
            "--cache-ttl" => {
                let v = it.next().ok_or("--cache-ttl requires an argument")?;
                a.cache_ttl = Some(
                    v.parse::<u64>()
                        .map_err(|_| format!("--cache-ttl expects seconds, got {v}"))?,
                );
            }
            "--no-cache" => a.no_cache = true,
            "--cache-dir" => {
                a.cache_dir = Some(PathBuf::from(
                    it.next().ok_or("--cache-dir requires an argument")?,
                ));
            }
            "--" => {
                // Stop parsing: pass everything that follows through to vize fmt
                for rest in it.by_ref() {
                    a.extra.push(rest);
                }
            }
            other => a.extra.push(other.to_string()),
        }
    }
    Ok(a)
}

/// Temporary file guard: removed when it goes out of scope unless keep_temp is set.
struct TempFile {
    path: PathBuf,
    keep: bool,
}

impl Drop for TempFile {
    fn drop(&mut self) {
        if !self.keep {
            let _ = fs::remove_file(&self.path);
        }
    }
}

/// `vize.path` next to this executable, written by the install scripts so the editor can launch
/// the bridge with a plain PATH and still find the vize the installer detected.
fn sidecar_vize() -> Option<PathBuf> {
    let exe = env::current_exe().ok()?;
    let file = exe.parent()?.join("vize.path");
    let text = fs::read_to_string(file).ok()?;
    let line = text.lines().next()?.trim().trim_matches('"').to_string();
    if line.is_empty() {
        None
    } else {
        Some(PathBuf::from(line))
    }
}

/// Where to look for vize, in order: `--exe`, `$VIZE_PATH`, the `vize.path` sidecar, then `vize`
/// on PATH. Nothing machine-specific is compiled in.
fn vize_candidates(explicit: &Option<PathBuf>) -> Vec<PathBuf> {
    let mut v = Vec::new();
    if let Some(p) = explicit {
        v.push(p.clone());
    }
    if let Ok(p) = env::var("VIZE_PATH") {
        if !p.trim().is_empty() {
            v.push(PathBuf::from(p));
        }
    }
    if let Some(p) = sidecar_vize() {
        v.push(p);
    }
    v.push(PathBuf::from("vize"));
    v
}

/// Distinguishes "the binary could not be launched" (try the next candidate) from "it ran and
/// failed" (retrying with another binary would just format twice).
enum RunOutcome {
    Ok,
    Failed(String),
    Unavailable(String),
}

fn run_vize(exe: &Path, dir: &Path, file: &Path, extra: &[String]) -> RunOutcome {
    let mut cmd = Command::new(exe);
    cmd.arg("fmt").arg("-w");
    for a in extra {
        cmd.arg(a);
    }
    cmd.arg(file)
        .current_dir(dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());

    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let out = match cmd.output() {
        Ok(o) => o,
        Err(e) => return RunOutcome::Unavailable(format!("failed to launch {}: {e}", exe.display())),
    };
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        return RunOutcome::Failed(format!(
            "{} exited with code {:?}: {}",
            exe.display(),
            out.status.code(),
            err.trim().chars().take(400).collect::<String>()
        ));
    }
    RunOutcome::Ok
}

/// Walk up from `dir` looking for .prettierrc* and return the file that was found
fn find_prettierrc(dir: &Path) -> Option<PathBuf> {
    const NAMES: [&str; 5] = [
        ".prettierrc",
        ".prettierrc.json",
        ".prettierrc.yaml",
        ".prettierrc.yml",
        ".prettierrc.json5",
    ];
    let mut cur = Some(dir);
    for _ in 0..32 {
        let d = cur?;
        for n in NAMES {
            let p = d.join(n);
            if p.is_file() {
                return Some(p);
            }
        }
        cur = d.parent();
    }
    None
}

/// Parse .prettierrc (JSON, or flat `key: value` YAML) into key/value pairs.
/// Only flat `key: value` entries are handled, which covers common prettier configs;
/// nested objects and arrays are ignored.
fn parse_flat(text: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for line in text.lines() {
        let l = line.trim();
        if l.is_empty()
            || l.starts_with('#')
            || l.starts_with("//")
            || l.starts_with('{')
            || l.starts_with('}')
            || l.starts_with('[')
        {
            continue;
        }
        let Some((k, v)) = l.split_once(':') else {
            continue;
        };
        let clean = |s: &str| {
            s.trim()
                .trim_end_matches(',')
                .trim()
                .trim_matches(|c| c == '"' || c == '\'')
                .to_string()
        };
        let (k, v) = (clean(k), clean(v));
        if k.is_empty() || v.is_empty() {
            continue;
        }
        out.push((k, v));
    }
    out
}

fn kebab(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    for c in s.chars() {
        if c.is_ascii_uppercase() {
            o.push('-');
            o.push(c.to_ascii_lowercase());
        } else {
            o.push(c);
        }
    }
    o
}

/// prettier config -> vize fmt command-line arguments (always in --key=value form, so
/// duplicates can be merged easily)
fn prettier_args_for(pairs: &[(String, String)]) -> Vec<String> {
    let mut a: Vec<String> = Vec::new();
    for (k, v) in pairs {
        let flag = match k.as_str() {
            "singleQuote" | "jsxSingleQuote" | "bracketSpacing" | "bracketSameLine" | "useTabs"
            | "semi" | "printWidth" | "tabWidth" | "quoteProps" | "trailingComma"
            | "arrowParens" | "endOfLine" => format!("--{}={v}", kebab(k)),
            _ => continue,
        };
        a.push(flag);
    }
    a
}

/// Extract the "key" of an argument: --tab-width=4 -> tab-width
fn flag_key(a: &str) -> Option<String> {
    if !a.starts_with('-') {
        return None;
    }
    let name = a.trim_start_matches('-').split('=').next().unwrap_or("");
    Some(name.to_string())
}

/// Merge derived and explicit arguments: any key that appears explicitly causes the derived
/// value to be dropped entirely (vize's behavior for duplicate arguments is unreliable;
/// `--no-semi --semi=true` still results in no-semi in practice)
fn merge_args(derived: Vec<String>, explicit: &[String]) -> Vec<String> {
    let explicit_keys: Vec<String> = explicit
        .iter()
        .filter_map(|a| flag_key(a))
        .map(|k| {
            if k == "no-semi" {
                "semi".to_string()
            } else {
                k
            }
        })
        .collect();
    let mut out: Vec<String> = derived
        .into_iter()
        .filter(|a| match flag_key(a) {
            Some(k) => !explicit_keys.contains(&k),
            None => true,
        })
        .collect();
    out.extend(explicit.iter().cloned());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_yaml_prettierrc() {
        let pairs = parse_flat(
            "singleQuote: true\nsemi: false\nprintWidth: 120\ntabWidth: 4\ntrailingComma: none\n",
        );
        let args = prettier_args_for(&pairs);
        assert_eq!(
            args,
            vec![
                "--single-quote=true",
                "--semi=false",
                "--print-width=120",
                "--tab-width=4",
                "--trailing-comma=none"
            ]
        );
    }

    #[test]
    fn parses_json_prettierrc() {
        let pairs = parse_flat("{\n  \"semi\": false,\n  \"useTabs\": false\n}\n");
        assert_eq!(
            prettier_args_for(&pairs),
            vec!["--semi=false", "--use-tabs=false"]
        );
    }

    #[test]
    fn ignores_unknown_keys() {
        let pairs = parse_flat("plugins: [\"x\"]\nproseWrap: always\nsemi: true\n");
        assert_eq!(prettier_args_for(&pairs), vec!["--semi=true"]);
    }

    #[test]
    fn explicit_args_override_derived() {
        let derived = vec!["--tab-width=4".to_string(), "--semi=false".to_string()];
        let explicit = vec!["--tab-width=2".to_string(), "--no-semi".to_string()];
        assert_eq!(
            merge_args(derived, &explicit),
            vec!["--tab-width=2".to_string(), "--no-semi".to_string()]
        );
    }

    #[test]
    fn kebab_cases() {
        assert_eq!(kebab("printWidth"), "print-width");
        assert_eq!(kebab("semi"), "semi");
        assert_eq!(kebab("jsxSingleQuote"), "jsx-single-quote");
    }
}

/// Candidate directories for the scratch file, most memory-friendly first.
///
/// `vize fmt` only accepts a path, but it resolves project configuration from the working
/// directory (verified: a file outside the project formats identically when cwd is the project),
/// so the scratch file may live anywhere. Linux offers real RAM filesystems (`/dev/shm`,
/// `$XDG_RUNTIME_DIR`); other platforms fall back to the buffer's own directory unless the user
/// points `--tmpdir` / `$VIZE_FMT_BRIDGE_TMPDIR` at a RAM disk they created.
fn tmpdir_candidates(explicit: Option<&Path>, buffer_dir: &Path) -> Vec<(PathBuf, String)> {
    let mut v: Vec<(PathBuf, String)> = Vec::new();

    if let Some(p) = explicit {
        v.push((p.to_path_buf(), "--tmpdir".to_string()));
    }
    if let Ok(p) = env::var("VIZE_FMT_BRIDGE_TMPDIR") {
        if !p.trim().is_empty() {
            v.push((PathBuf::from(&p), "$VIZE_FMT_BRIDGE_TMPDIR".to_string()));
        }
    }

    #[cfg(target_os = "linux")]
    {
        v.push((PathBuf::from("/dev/shm"), "tmpfs /dev/shm".to_string()));
        if let Ok(x) = env::var("XDG_RUNTIME_DIR") {
            if !x.trim().is_empty() {
                v.push((PathBuf::from(x), "tmpfs $XDG_RUNTIME_DIR".to_string()));
            }
        }
    }

    v.push((env::temp_dir(), "OS temp dir".to_string()));
    v.push((buffer_dir.to_path_buf(), "buffer directory".to_string()));
    v
}

fn fnv1a64(mut h: u64, bytes: &[u8]) -> u64 {
    const PRIME: u64 = 0x100000001b3;
    for b in bytes {
        h ^= *b as u64;
        h = h.wrapping_mul(PRIME);
    }
    h
}

/// Cache key: everything that changes the output (binary identity, arguments, extension, text).
fn cache_key(exe: &Path, ext: &str, extra: &[String], text: &str) -> String {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    h = fnv1a64(h, exe.to_string_lossy().as_bytes());
    if let Ok(md) = fs::metadata(exe) {
        h = fnv1a64(h, &md.len().to_le_bytes());
        if let Ok(t) = md.modified() {
            if let Ok(d) = t.duration_since(UNIX_EPOCH) {
                h = fnv1a64(h, &d.as_secs().to_le_bytes());
            }
        }
    }
    h = fnv1a64(h, ext.as_bytes());
    for a in extra {
        h = fnv1a64(h, a.as_bytes());
        h = fnv1a64(h, b"\0");
    }
    h = fnv1a64(h, text.as_bytes());
    format!("{h:016x}-{}", text.len())
}

fn cache_get(dir: &Path, key: &str, ttl: std::time::Duration) -> Option<String> {
    let path = dir.join(format!("{key}.out"));
    let md = fs::metadata(&path).ok()?;
    let age = md.modified().ok()?.elapsed().ok()?;
    if age > ttl {
        let _ = fs::remove_file(&path);
        return None;
    }
    fs::read_to_string(&path).ok()
}

fn cache_put(dir: &Path, key: &str, text: &str) {
    if fs::create_dir_all(dir).is_err() {
        return;
    }
    let _ = fs::write(dir.join(format!("{key}.out")), text.as_bytes());
    prune_cache(dir);
}

/// Drop stale entries now and then so the cache directory cannot grow without bound.
fn prune_cache(dir: &Path) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut entries: Vec<(PathBuf, std::time::SystemTime)> = Vec::new();
    for e in rd.flatten() {
        let Ok(md) = e.metadata() else { continue };
        if !md.is_file() {
            continue;
        }
        entries.push((e.path(), md.modified().unwrap_or(UNIX_EPOCH)));
    }
    if entries.len() <= 256 {
        return;
    }
    entries.sort_by_key(|(_, m)| *m);
    for (path, _) in entries.iter().take(entries.len() - 128) {
        let _ = fs::remove_file(path);
    }
}

fn main() {
    // Return a code rather than calling process::exit: exiting early skips TempFile's Drop and
    // leaves the temporary file behind in the user's project
    let code = real_main();
    std::process::exit(code);
}

fn real_main() -> i32 {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("vize-fmt-bridge: {e}\n\n{}", usage());
            return 2;
        }
    };
    let fail_code = if args.strict { 1 } else { 0 };

    // 1. Read stdin
    let mut raw = Vec::new();
    if let Err(e) = io::stdin().read_to_end(&mut raw) {
        eprintln!("vize-fmt-bridge: failed to read stdin: {e}");
        return fail_code;
    }
    let input = match String::from_utf8(raw) {
        Ok(s) => s,
        Err(e) => {
            // Not UTF-8: cannot format, so echo the raw bytes back
            eprintln!("vize-fmt-bridge: input is not UTF-8; passing it through unchanged");
            let _ = io::stdout().write_all(e.as_bytes());
            return 0;
        }
    };

    if input.trim().is_empty() {
        let _ = io::stdout().write_all(input.as_bytes());
        return 0;
    }

    // 2. Derive the directory (absolute path) and extension
    let ext = args
        .ext
        .clone()
        .or_else(|| {
            args.path
                .as_ref()
                .and_then(|p| p.extension())
                .map(|e| e.to_string_lossy().to_lowercase())
        })
        .unwrap_or_else(|| "ts".to_string());

    let cwd = env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let dir = match &args.path {
        Some(p) => {
            let abs = if p.is_absolute() {
                p.clone()
            } else {
                cwd.join(p)
            };
            abs.parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| cwd.clone())
        }
        None => cwd.clone(),
    };
    // Normalize to an absolute path (std::path::absolute does not add a \\?\ prefix like
    // canonicalize does)
    let dir = std::path::absolute(&dir).unwrap_or(dir);

    // 2b. Merge arguments: derived from .prettierrc + explicit passthrough (explicit wins over
    // derived; vize's handling of duplicate arguments is unreliable)
    let mut derived: Vec<String> = Vec::new();
    if !args.no_prettierrc {
        if let Some(p) = find_prettierrc(&dir) {
            if let Ok(text) = fs::read_to_string(&p) {
                derived.extend(prettier_args_for(&parse_flat(&text)));
            }
        }
    }
    let extra = merge_args(derived, &args.extra);

    if args.print_args {
        eprintln!("vize fmt -w {}", extra.join(" "));
        return 0;
    }

    // 2c. Result cache: identical (binary, arguments, extension, text) within the TTL skips vize
    //     entirely, which is the only way to "not launch vize again" — `vize fmt` is a one-shot
    //     CLI with no server mode, so there is no process that could stay warm.
    let ttl_secs = match args.cache_ttl {
        Some(s) => s,
        None => env::var("VIZE_FMT_BRIDGE_CACHE_TTL")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
            .unwrap_or(DEFAULT_CACHE_TTL_SECS),
    };
    let cache_enabled = !args.no_cache && ttl_secs > 0;
    let cache_dir = if cache_enabled {
        let base = match &args.cache_dir {
            Some(d) => d.clone(),
            None => tmpdir_candidates(args.tmpdir.as_deref(), &dir)
                .into_iter()
                .next()
                .map(|(d, _)| d)
                .unwrap_or_else(|| dir.clone()),
        };
        Some(base.join("vize-fmt-cache"))
    } else {
        None
    };

    let key_exe = vize_candidates(&args.exe)
        .into_iter()
        .find(|p| p.is_absolute() && p.exists())
        .unwrap_or_else(|| PathBuf::from("vize"));
    let key = cache_key(&key_exe, &ext, &extra, &input);

    if let Some(cd) = &cache_dir {
        if let Some(hit) = cache_get(cd, &key, std::time::Duration::from_secs(ttl_secs)) {
            if args.timing {
                eprintln!(
                    "vize-fmt-bridge: cache=hit ttl={}s dir={} (vize not launched)",
                    ttl_secs,
                    cd.display()
                );
            }
            let _ = io::stdout().write_all(hit.as_bytes());
            return 0;
        }
    }

    // 3. Write the scratch file. `vize fmt` needs a real path, but it discovers project config
    //    from the working directory, so the file may live anywhere — prefer a RAM-backed directory
    //    so the buffer never has to touch the disk (matters on spinning disks).
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let name = format!("vize-fmt-{}-{}.{}", std::process::id(), nanos, ext);

    let passthrough = |reason: &str, input: &str| {
        eprintln!("vize-fmt-bridge: {reason}; passing input through unchanged");
        let _ = io::stdout().write_all(input.as_bytes());
    };

    let t_write = Instant::now();
    let mut chosen: Option<(TempFile, String)> = None;
    let mut write_err = String::new();
    for (cand_dir, label) in tmpdir_candidates(args.tmpdir.as_deref(), &dir) {
        let tmp = TempFile {
            path: cand_dir.join(&name),
            keep: args.keep_temp,
        };
        match fs::write(&tmp.path, input.as_bytes()) {
            Ok(()) => {
                chosen = Some((tmp, label));
                break;
            }
            Err(e) => write_err = format!("{}: {e}", cand_dir.display()),
        }
    }
    let write_elapsed = t_write.elapsed();

    let Some((tmp, tmp_label)) = chosen else {
        passthrough(&format!("failed to write the scratch file ({write_err})"), &input);
        return fail_code;
    };
    // Pass the scratch file to vize as an absolute path (cwd stays `dir`, so config discovery is
    // unaffected)
    let tmp_abs = std::path::absolute(&tmp.path).unwrap_or_else(|_| tmp.path.clone());

    // 4. Try each candidate vize executable in order
    let t_run = Instant::now();
    let mut last_err = String::new();
    let mut ok = false;
    for exe in vize_candidates(&args.exe) {
        match run_vize(&exe, &dir, &tmp_abs, &extra) {
            RunOutcome::Ok => {
                ok = true;
                break;
            }
            // It ran and failed: another binary would not help, and would format twice.
            RunOutcome::Failed(e) => {
                last_err = e;
                break;
            }
            RunOutcome::Unavailable(e) => last_err = e,
        }
    }
    let run_elapsed = t_run.elapsed();

    if !ok {
        passthrough(&last_err, &input);
        return fail_code;
    }

    // 5. Read the result back and write it out
    let t_read = Instant::now();
    let result = fs::read_to_string(&tmp.path);
    let read_elapsed = t_read.elapsed();

    if args.timing {
        eprintln!(
            "vize-fmt-bridge: cache={} ttl={}s scratch in {} ({}) write={:.1}ms vize={:.1}ms read={:.1}ms",
            if cache_dir.is_some() { "miss" } else { "off" },
            ttl_secs,
            tmp.path.parent().map(|p| p.display().to_string()).unwrap_or_default(),
            tmp_label,
            write_elapsed.as_secs_f64() * 1000.0,
            run_elapsed.as_secs_f64() * 1000.0,
            read_elapsed.as_secs_f64() * 1000.0,
        );
    }

    match result {
        Ok(text) => {
            if let Some(cd) = &cache_dir {
                cache_put(cd, &key, &text);
            }
            let _ = io::stdout().write_all(text.as_bytes());
            0
        }
        Err(e) => {
            passthrough(&format!("failed to read back the scratch file: {e}"), &input);
            fail_code
        }
    }
}
