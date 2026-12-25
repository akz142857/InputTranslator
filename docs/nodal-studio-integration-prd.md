# Nodal Studio 终端焦点与助手回复联动开发需求文档

- **目标产品**：Nodal Studio（macOS，Tauri 2 + Rust，`com.claycosmos.nodalstudio`）
- **联动对象**：InputTranslator（macOS，`com.claycosmos.InputTranslator`）
- **协议版本**：`v1`
- **适用平台**：macOS（其他平台保持无操作 / no-op，不影响跨平台构建）

---

## 1. 背景与目标

### 1.1 问题背景
用户在 Nodal Studio 的内置终端中使用 Claude Code（以及 Codex CLI / Gemini CLI）时，InputTranslator 无法自动识别当前聚焦的终端会话并读取助手最新回复：
1. InputTranslator 原有的终端会话定位依赖 AppleScript 查询 `Terminal.app` / `iTerm2` 当前标签页的 TTY；Nodal Studio 作为 Tauri 桌面应用不提供 AppleScript 字典。
2. InputTranslator 的「写提示词」粘贴前焦点校验依赖 macOS 辅助功能（Accessibility）；WebView / 自绘终端画布在多标签、多终端分屏切换时，辅助功能树无法可靠区分具体终端面板或模态弹窗遮挡，容易出现无法定位输入焦点或贴错面板的问题。

### 1.2 改造目标
采用 **私有原子 JSON 状态文件** 协议，由 Nodal Studio 在 macOS 上实时发布当前聚焦终端的只读元数据，供 InputTranslator 读取与监听：
1. **读回复自动识别与实时跟随**：在 Nodal Studio 终端中运行 Claude Code / Codex CLI / Gemini CLI 时，InputTranslator 自动识别当前聚焦终端的 TTY 会话，读取并翻译该会话的最新回复；置顶浮窗时，切换终端面板或收到新回复均可自动刷新。
2. **多终端严格隔离**：同时开启多个窗口、标签页、终端节点或分屏时，精确匹配当前聚焦面板，不发生回复串台。
3. **写提示词安全粘贴**：粘贴前校验窗口、终端面板 ID 与弹窗遮挡状态；若用户在翻译期间切换了终端面板或打开了弹窗，中止粘贴并保留译文。
4. **零权限弹窗与极低开销**：不需要 macOS 自动化（AppleEvents）权限，也不需要拉起外部 CLI 进程。

> InputTranslator 侧已完成对应适配（见 `NodalStudioAdapter.swift`、`TerminalReplyReader.swift`、`ApplicationTargetManager.swift`、`AppDelegate.swift`），本文档定义 Nodal Studio 侧需实现的协议与接入要求。

---

## 2. 接口协议规范（Schema v1）

### 2.1 文件路径与权限安全要求
InputTranslator 在读取时会强制执行安全校验，**任何一项不满足都会拒绝读取并视为无有效焦点**：

| 项目 | 要求 |
| --- | --- |
| **根目录** | macOS 系统每用户临时目录 `_CS_DARWIN_USER_TEMP_DIR`（通过 `libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, ...)` 获取，通常形如 `/var/folders/<xx>/<yy>/T/`）。**禁止硬编码 `/tmp`**，也不要依赖可能被 shell 覆盖的 `$TMPDIR`。 |
| **子目录路径** | `<DARWIN_USER_TEMP_DIR>/com.claycosmos.nodalstudio.terminal-focus` |
| **子目录权限** | `0700`（仅当前 UID 可读/写/执行，`st_mode & 0o077 == 0`），且不能是符号链接（`O_NOFOLLOW`）。 |
| **文件名** | `focus.json` |
| **文件权限** | `0600`，必须是常规文件（`S_IFREG`）、当前 UID 所有、非符号链接。 |
| **文件大小上限** | ≤ `64 KiB`（65536 字节）。 |
| **写入方式** | **必须原子替换**：在同目录下以 `O_CREAT | O_EXCL`（`create_new(true)`）创建临时文件（如 `.focus-<pid>-<ts>.tmp`），写入完整 JSON 后 `fsync` 并 `rename` 覆盖 `focus.json`。禁止直接截断原地写入（避免读取端读到半截 JSON，且 InputTranslator 依赖目录级写事件监听文件替换）。 |

### 2.2 JSON Schema 定义

```json
{
  "version": 1,
  "pid": 12345,
  "window": "main",
  "terminal": "term-abc123",
  "tty": "/dev/ttys005",
  "shell_pid": 12400,
  "focused": true,
  "overlay": false
}
```

#### 字段说明与校验规则

| 字段 | 类型 | 必填 | InputTranslator 校验规则与语义 |
| --- | --- | --- | --- |
| `version` | `u32` | 必填 | 必须为 `1`。 |
| `pid` | `u32`（`pid_t`） | 必填 | Nodal Studio 主进程 PID（`std::process::id()`）。InputTranslator 会比对 `pid == NSRunningApplication.processIdentifier`，自动过滤崩溃残留的旧文件。 |
| `window` | `String` | 必填 | 当前活动窗口的唯一标识（如 Tauri window label `"main"`），必须非空。用于跨窗口切换时使旧粘贴目标失效。 |
| `terminal` | `String` | 必填 | 当前终端会话 / 面板 / 节点的唯一 ID，必须非空。用于同窗口内切换终端标签或分屏时使旧粘贴目标失效。 |
| `tty` | `String \| null` | 建议填写 | 本地 PTY 从设备路径，例如 `"/dev/ttys005"`。若非空则必须匹配正则 `^/dev/ttys[0-9A-Za-z]+$`；无本地 PTY（如纯远程终端）时可省略或填 `null` / `""`。 |
| `shell_pid` | `u32 \| null` | 可选回退 | 该终端 PTY 启动的根 shell 进程 PID（例如 `portable-pty` 的 `child.process_id()`）。若填写必须 `> 1`。当 `tty` 未提供时，InputTranslator 会自动通过 `shell_pid` 查询其控制终端 `e_tdev` 并定位前台进程组。**推荐同时提供 `tty` 和 `shell_pid`，或至少提供其一**。 |
| `focused` | `bool` | 必填 | 必须为 `true` 时才认为当前焦点位于终端面板。详见第 3 节状态语义。 |
| `overlay` | `bool \| null` | 可选（默认 `false`） | 当窗口上方存在遮挡终端输入的模态弹窗、命令面板、设置页、确认框等浮层时置为 `true`。为 `true` 时 InputTranslator 拒绝将该终端作为当前目标。 |

#### 合法示例
1. **本地 PTY 终端（推荐完整字段）**
   ```json
   {"version":1,"pid":4321,"window":"main","terminal":"node-term-1","tty":"/dev/ttys005","shell_pid":4400,"focused":true,"overlay":false}
   ```
2. **仅提供 `shell_pid`（未保存 TTY 路径时自动回退）**
   ```json
   {"version":1,"pid":4321,"window":"main","terminal":"node-term-2","shell_pid":4401,"focused":true,"overlay":false}
   ```
3. **无本地 PTY 的远程终端（支持写提示词焦点保护，读回复提示切回本地会话）**
   ```json
   {"version":1,"pid":4321,"window":"main","terminal":"ssh-prod-1","focused":true,"overlay":false}
   ```
4. **当前焦点在非终端控件（如编辑器 / 搜索框）**
   ```json
   {"version":1,"pid":4321,"window":"main","terminal":"node-term-1","tty":"/dev/ttys005","shell_pid":4400,"focused":false,"overlay":false}
   ```

---

## 3. 交互状态机与关键语义（重点防踩坑）

### 3.1 `focused` 字段的精确定义（最关键）
> **切勿在 macOS 窗口失去系统焦点（`window.onblur` / `WindowEvent::Focused(false)`）时将 `focused` 置为 `false`！**

原因：用户按下快捷键唤起 InputTranslator、或点击置顶的 InputTranslator 浮窗时，macOS 会把系统焦点从 Nodal Studio 切到 InputTranslator，导致 Nodal Studio 收到 OS 窗口失焦事件。如果此时把 `focused` 改成了 `false`，InputTranslator 就无法知道用户刚才正在使用哪个终端，会导致**读回复失败**与**粘贴无法还原目标**。

正确的判定原则：
- `focused` 表示 **「在 Nodal Studio 当前活跃窗口内部，键盘焦点归属的 UI 区域是否为终端面板」**。
- **保持 `focused: true`**：Nodal Studio 失去 macOS 前台激活状态（切去 InputTranslator 或其他 App）。
- **设为 `focused: false`**：用户在 Nodal Studio 内部点击了代码编辑器、侧边栏搜索框、节点属性输入框、设置表单、画布空白区等非终端控件，或当前终端被关闭且没有自动聚焦到另一个终端。

### 3.2 触发更新的事件矩阵

| 用户操作 / 系统事件 | Nodal Studio 应执行的操作 |
| --- | --- |
| 点击/聚焦某终端面板或终端节点 | 原子写入 `focus.json`：`focused: true`，更新 `window`、`terminal`、`tty`、`shell_pid`、`overlay` |
| 切换终端标签页 / 分屏 / 终端节点 | 原子写入 `focus.json`：更新为新激活终端的 `terminal`、`tty`、`shell_pid`（保留 `focused: true`） |
| 多窗口模式下切换 Nodal Studio 内部活动窗口 | 若新活动窗口的焦点在终端上，更新为该窗口及对应终端信息；否则写 `focused: false` |
| 打开模态框 / 命令面板 / 设置弹窗 / 确认对话框 | 原子写入 `focus.json`：`overlay: true` |
| 关闭上述覆盖层且焦点回到终端 | 原子写入 `focus.json`：`overlay: false`，`focused: true` |
| 在 Nodal Studio 内点击非终端输入框或空白区域 | 原子写入 `focus.json`：`focused: false` |
| 关闭当前聚焦的终端会话 / PTY 进程退出 | 若自动切换聚焦到另一个终端，写入新终端信息；否则写 `focused: false`（并清空 `tty`/`shell_pid`）或删除 `focus.json` |
| 用户切到 InputTranslator 或其他 macOS App | **不修改 `focused`**（保持现有 `focus.json`） |
| Nodal Studio 正常退出（`RunEvent::Exit`） | 删除 `focus.json`（失败可忽略） |

---

## 4. Claude Code / CLI 助手运行环境前提核对

InputTranslator 读取助手回复依赖两段拼接：
- **写入端**：Claude Code 完成一轮回复后触发 `~/.claude/settings.json` 中的 `Stop` hook，执行 `InputTranslator --inputtranslator-claude-hook`，通过向上遍历父进程读取当前进程的控制终端设备 `e_tdev` 和进程组 `pbi_pgid`，把回复写入 `replies.json`。
- **读取端**：InputTranslator 从 Nodal Studio 的 `focus.json` 拿到 `tty`（或 `shell_pid` 的 `e_tdev`），查找该 TTY 的前台进程组 `e_tpgid`，与 `replies.json` 中的记录精确匹配。

因此，Nodal Studio 侧必须确认以下两项（如不满足需一并核查）：
1. **终端使用标准 PTY**：内置终端必须通过真实伪终端（如 `portable-pty` / `openpty`）启动 shell 与 `claude` / `codex` / `gemini`，确保子进程挂在 `/dev/ttysXXX` 上（`e_tdev != NODEV`），而不是无 TTY 的 stdio pipe。
2. **保留用户级 Hooks**：启动内置终端的环境变量中，不要意外覆盖 `CLAUDE_CONFIG_DIR`、`CODEX_HOME`、`GEMINI_CLI_HOME`，也不要注入禁用用户级 hooks 的启动参数，确保用户通过 InputTranslator 设置页写入 `~/.claude/settings.json` 的 hook 能正常触发。

---

## 5. Nodal Studio（Tauri 2 + Rust）改造清单与参考实现

### 5.1 依赖检查（`src-tauri/Cargo.toml`）
确保 macOS 目标具备 `libc`、`serde`、`serde_json`（Tauri 2 项目通常已包含 `serde` / `serde_json`）：
```toml
[target.'cfg(target_os = "macos")'.dependencies]
libc = "0.2"
```

### 5.2 新增 Rust 后端模块：`src-tauri/src/terminal_focus.rs`

```rust
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[cfg(target_os = "macos")]
use std::{
    ffi::CStr,
    fs::{self, OpenOptions},
    io::Write,
    os::unix::{
        fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
        io::RawFd,
    },
    time::{SystemTime, UNIX_EPOCH},
};

const FOCUS_DIR_NAME: &str = "com.claycosmos.nodalstudio.terminal-focus";
const FOCUS_FILE_NAME: &str = "focus.json";

#[derive(Debug, Clone, Deserialize)]
pub struct TerminalFocusUpdate {
    pub window: String,
    pub terminal: String,
    pub focused: bool,
    #[serde(default)]
    pub overlay: bool,
}

#[derive(Debug, Clone, Serialize)]
struct TerminalFocusPayload {
    version: u32,
    pid: u32,
    window: String,
    terminal: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    tty: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    shell_pid: Option<u32>,
    focused: bool,
    overlay: bool,
}

/// 从 PTY master fd 提取 macOS 从设备路径（如 "/dev/ttys005"）。
/// 创建 PTY 时调用一次并随终端会话元数据缓存即可。
#[cfg(target_os = "macos")]
pub fn tty_name_from_master_fd(master_fd: RawFd) -> Option<String> {
    let mut buf = [0 as libc::c_char; 128];
    let rc = unsafe { libc::ptsname_r(master_fd, buf.as_mut_ptr(), buf.len()) };
    if rc == 0 {
        let name = unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().ok()?;
        if name.starts_with("/dev/ttys") {
            return Some(name.to_owned());
        }
    }
    None
}

#[cfg(not(target_os = "macos"))]
pub fn tty_name_from_master_fd(_master_fd: i32) -> Option<String> {
    None
}

#[cfg(target_os = "macos")]
fn darwin_user_temp_dir() -> PathBuf {
    unsafe {
        let len = libc::confstr(libc::_CS_DARWIN_USER_TEMP_DIR, std::ptr::null_mut(), 0);
        if len > 0 {
            let mut buf = vec![0u8; len];
            if libc::confstr(
                libc::_CS_DARWIN_USER_TEMP_DIR,
                buf.as_mut_ptr() as *mut libc::c_char,
                len,
            ) == len
            {
                if let Ok(path) = CStr::from_bytes_with_nul(&buf)
                    .map(|c| c.to_string_lossy().into_owned())
                {
                    return PathBuf::from(path);
                }
            }
        }
    }
    std::env::temp_dir()
}

#[cfg(target_os = "macos")]
fn focus_dir() -> PathBuf {
    darwin_user_temp_dir().join(FOCUS_DIR_NAME)
}

#[cfg(target_os = "macos")]
pub fn publish_terminal_focus(
    window: String,
    terminal: String,
    tty: Option<String>,
    shell_pid: Option<u32>,
    focused: bool,
    overlay: bool,
) -> std::io::Result<()> {
    let dir = focus_dir();
    if !dir.exists() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)?;
    } else {
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    }

    let payload = TerminalFocusPayload {
        version: 1,
        pid: std::process::id(),
        window,
        terminal,
        tty: tty.filter(|s| !s.is_empty()),
        shell_pid: shell_pid.filter(|&p| p > 1),
        focused,
        overlay,
    };
    let bytes = serde_json::to_vec(&payload)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;

    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = dir.join(format!(".focus-{}-{}.tmp", std::process::id(), nonce));
    let final_path = dir.join(FOCUS_FILE_NAME);

    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp_path)?;
    if let Err(err) = file.write_all(&bytes).and_then(|_| file.sync_all()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);

    if let Err(err) = fs::rename(&tmp_path, &final_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    Ok(())
}

#[cfg(not(target_os = "macos"))]
pub fn publish_terminal_focus(
    _window: String,
    _terminal: String,
    _tty: Option<String>,
    _shell_pid: Option<u32>,
    _focused: bool,
    _overlay: bool,
) -> std::io::Result<()> {
    Ok(())
}

#[cfg(target_os = "macos")]
pub fn clear_terminal_focus() {
    let _ = fs::remove_file(focus_dir().join(FOCUS_FILE_NAME));
}

#[cfg(not(target_os = "macos"))]
pub fn clear_terminal_focus() {}
```

### 5.3 PTY 管理器改造
在 Nodal Studio 的 PTY 会话数据结构中补充保存两个只读字段：
1. `tty: Option<String>`：创建 PTY 后立即通过 `tty_name_from_master_fd(master_fd)` 获取并缓存（如使用 `portable-pty`，可通过 `pair.master.as_raw_fd()` 读取；注意若 `portable-pty` 的 `MasterPty` 在关闭后 fd 失效，所以应在创建时提取一次字符串保存）。
2. `shell_pid: Option<u32>`：通过 `child.process_id()` 保存。
3. 当某 PTY 被销毁或退出时，如果它恰好是当前记录的聚焦终端，触发一次 `publish_terminal_focus(..., focused: false, ...)` 或清理焦点。

### 5.4 暴露 Tauri Command 与应用退出清理
1. 新增 Tauri Command（如 `set_terminal_focus`）：
   - 接收前端传入的 `TerminalFocusUpdate`（`window`、`terminal`、`focused`、`overlay`）。
   - 由 Rust 后端根据 `terminal` ID 从 PTY 管理器查出对应的 `tty` 和 `shell_pid`（前端无需感知系统 TTY 路径或 PID）。
   - 对相同状态做简单去重（避免高频重复写盘），状态变化时调用 `publish_terminal_focus(...)`。
2. 在 Tauri 应用退出回调（`app.run(|_handle, event| { if let RunEvent::Exit = event { terminal_focus::clear_terminal_focus(); } })`）中调用 `clear_terminal_focus()`。

### 5.5 前端接入点
在前端终端容器与全局 UI 状态层接入 `invoke("set_terminal_focus", { ... })`：
1. **终端聚焦 / 切换**：终端实例（如 `xterm.js`）获得焦点、或切换活跃终端标签/分屏/节点时，上报 `{ window: getCurrentWindow().label, terminal: activeTerminalId, focused: true, overlay: hasOpenOverlay }`。
2. **非终端元素聚焦**：在 Nodal Studio 内部，焦点移入非终端的 `<input>` / `<textarea>` / 富文本/代码编辑器或画布空白区时，上报 `{ ..., focused: false }`。**注意**：监听 DOM `focusin` / 终端内部状态，不要在 `window` 的 `blur` 事件里把 `focused` 设为 `false`。
3. **覆盖层状态**：命令面板、模态框、设置对话框等打开/关闭时，实时同步更新 `overlay: true / false`。

---

## 6. 联调与验收清单（QA Checklist）

### 6.1 协议文件与权限验证
在 Nodal Studio 聚焦某个终端面板后，在终端执行：
```bash
FOCUS_DIR="$(getconf DARWIN_USER_TEMP_DIR)com.claycosmos.nodalstudio.terminal-focus"
ls -ld "$FOCUS_DIR"
ls -l "$FOCUS_DIR/focus.json"
cat "$FOCUS_DIR/focus.json"
```
验收标准：
- 目录权限为 `drwx------`（`0700`），属主为当前用户。
- `focus.json` 权限为 `-rw-------`（`0600`），非符号链接。
- JSON 中 `version == 1`，`pid` 与正在运行的 `nodalstudio-desktop` PID 一致，`focused == true`，`overlay == false`，`tty` 形如 `/dev/ttysXXX`（或 `shell_pid` 为该终端 shell 的真实 PID）。

### 6.2 读回复端到端验证
1. 在 InputTranslator「设置 → 助手接入」中确认 Claude Code 已连接。
2. 在 Nodal Studio 内置终端启动 `claude` 并完成一轮回复。
3. 切到 InputTranslator「读回复」或按 `⌘⌥⇧Space`：
   - 不应再提示「从 Terminal 或 iTerm2 打开…」，也不应弹出 macOS 自动化权限请求；
   - 应直接读取并翻译当前终端面板中 Claude Code 的最新回复，顶部来源显示 `Nodal Studio`。
4. **置顶实时刷新**：点亮 InputTranslator 图钉置顶，继续在 Nodal Studio 的 Claude Code 中提问，回复完成瞬间浮窗自动更新为最新回复。
5. **多面板防串台**：在 Nodal Studio 中同时打开终端 A（运行 Claude Code）和终端 B（运行另一个 Claude Code 或普通 shell）：
   - 聚焦终端 A → 读取到终端 A 的回复；
   - 切到终端 B → 浮窗自动切换为终端 B 的回复（若 B 无回复则不误显示 A 的新回复）；
   - 切回终端 A → 恢复显示终端 A 的回复。

### 6.3 写提示词与焦点安全验证
1. 聚焦 Nodal Studio 终端面板，唤起 InputTranslator「写提示词」：
   - 左下角显示终端图标 + `Nodal Studio`；
   - 输入中文并按 `⌘↵`，译文准确粘贴到当前聚焦终端。
2. 唤起「写提示词」后，在 Nodal Studio 中切换到另一个终端面板，再点粘贴：
   - InputTranslator 应检测到焦点变化并中止粘贴，提示「输入位置已变化」，译文保留。
3. 在 Nodal Studio 中打开命令面板或模态弹窗（`overlay: true`），尝试粘贴：
   - 应拒绝粘贴到遮挡的终端面板。
4. 在 Nodal Studio 中点击普通搜索框 / 文本输入框（`focused: false`），唤起「写提示词」：
   - 应自动回退标准辅助功能识别，正常向该输入框粘贴。

### 6.4 退出与异常恢复验证
1. 正常退出 Nodal Studio 后，`focus.json` 被删除。
2. `kill -9` 强杀 Nodal Studio 并重新打开后，新进程 PID 变更；在未写入新 `focus.json` 前，InputTranslator 不会误用旧进程残留的 `focus.json`。
