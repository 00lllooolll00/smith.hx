# smith.hx

面向 Helix（Steel 插件分支）的声明式插件管理器，基于 Steel 官方包管理器 [Forge](https://github.com/mattwparas/steel/tree/master/crates/forge)。

本分支在原版 `kn66/smith.hx` 基础上重点增强了**声明式懒加载（Lazy Loading）**与**启动性能优化**：

- **内存缓存与零冗余 I/O**：缓存 `registry.scm`，已安装且未变更的插件启动时不再重复写盘，也不再在 `smith-init` 中二次重复加载。
- **全能声明式 `smith-plugin` 子句**（支持任意顺序组合）：
  - `(cmd ...)`：按命令名懒加载，自动生成轻量级全局桩函数；首次执行 `:命令` 或触发快捷键时加载插件、执行 `(config ...)` 并透传参数，后续直调真实函数零开销。
  - `(event ...)`：按 Helix 钩子事件（如 `'document-opened`、`'post-insert-char` 等）懒加载。
  - `(defer)` / `(defer ms)`：延迟到 Helix 完成首屏渲染后在事件循环加载（或延迟指定毫秒数）。
  - `(lazy #true|#false)`：显式指定懒加载或立即加载；声明了 `cmd` / `event` / `defer` 时自动开启懒加载，并自动提取 `(bind ...)` 中以 `:` 开头的命令生成桩函数。
  - `(enabled expr)`：声明式开关；设为 `#false` 时跳过加载与快捷键绑定，但保留声明状态，不会被 `smith-prune` 误卸载。
  - `(entry "file.scm")`：显式指定入口文件，同时自动支持 `foo.hx` 包名识别 `foo.scm` 入口。
- **内置加载状态与耗时分析**：`:smith-list` 展示实时加载状态与耗时，新增 `:smith-profile` 按加载耗时排序输出报告。

## 环境要求

- 启用 Steel 支持编译的 Helix
- `PATH` 中可用的 `forge` 命令

## 安装

通过 Forge 直接安装本仓库：

```sh
forge pkg install --git https://github.com/00lllooolll00/smith.hx.git --force
```

本地开发仓库安装：

```sh
forge install /path/to/smith.hx --force
```

## 在 `init.scm` 中声明插件

```scheme
(require (only-in "smith.hx/smith.scm"
                  smith-plugin
                  smith-prune
                  smith-init))

;; 1. 命令懒加载 + 自动快捷键绑定（打开文件零开销，首次按 Space e 时加载）
(smith-plugin "https://github.com/Ra77a3l3-jar/forest.hx.git"
  (cmd "forest-open" "forest-close")
  (config
   (forest-configure! 'left #:ignore (list ".git" "target" "__pycache__"))
   (forest-set-style! 'mini))
  (bind
   ("normal" ("space" "e") ":forest-open")))

;; 2. 仅声明 (lazy #true) + (bind ...)，自动从 ":Git" 推导懒加载命令
(smith-plugin "https://github.com/00lllooolll00/xit.hx.git"
  (lazy #true)
  (cmd "Git" "git" "git-diff")
  (bind
   ("normal" ("space" "g") ":Git")))

;; 3. 首屏渲染后延迟加载（常驻 UI / 后台类插件推荐）
(smith-plugin "https://github.com/Ra77a3l3-jar/moka.hx.git"
  (defer 20)
  (config
   (moka-bufferline-enable!)
   (moka-enable!)))

;; 4. 事件触发懒加载
(smith-plugin "https://github.com/Xerxes-2/wakatime.hx.git"
  (event 'document-opened 'document-saved))

;; 5. 临时禁用插件（保留安装状态，不被 smith-prune 清理）
(smith-plugin "https://github.com/mtul0729/helix-fcitx-focus.git"
  (enabled #false))

;; 所有 smith-plugin 声明完成后执行同步与延迟调度
(smith-init)
```

### 子句说明

所有子句均可以任意顺序出现（也支持合并多个同类子句）：

| 子句 | 说明 |
| :--- | :--- |
| `(init form ...)` | 在安装/加载前直接在 `init.scm` 顶层作用域执行，不可引用插件导出 |
| `(config form ...)` | 延迟求值的配置代码；立即加载插件在启动后执行，懒加载插件在**首次加载完成瞬间**执行一次 |
| `(bind (mode (keys ...) cmd) ...)` | 声明式全局快捷键，启动时注册；若启用懒加载，会自动为 `":cmd"` 目标注册命令桩 |
| `(cmd name ...)` | 注册懒加载命令（支持 `"oil"`、`":oil"` 或符号 `oil`），自动启用懒加载 |
| `(event ev ...)` | 注册 Helix hook（如 `'document-opened`），首次触发时加载插件并执行配置 |
| `(defer)` / `(defer ms)` | 首屏渲染后调度加载；无参数或 `0` 使用 `enqueue-thread-local-callback`，正整数使用延迟毫秒回调 |
| `(lazy #true \| #false)` | 显式覆盖自动懒加载判定（未写任何触发子句时默认立即加载，保持向后兼容） |
| `(enabled expr)` | 布尔开关；`#false` 时不加载、不绑定快捷键，也不被 `smith-prune` 移除 |
| `(entry "file.scm")` | 覆盖自动入口检测，也可继续使用四元组 `(source name entry [branch])` |

## Helix 命令

在 `helix.scm` 中导出所需命令后，即可在 Helix 命令行直接调用：

```scheme
(require (only-in "smith.hx/smith.scm"
                  smith-install
                  smith-init
                  smith-self-update
                  smith-ensure
                  smith-configure!
                  smith-lock
                  smith-restore
                  smith-prune
                  smith-update
                  smith-remove
                  smith-enable
                  smith-disable
                  smith-load
                  smith-load-all
                  smith-list
                  smith-profile))

(provide smith-install
         smith-init
         smith-self-update
         smith-ensure
         smith-configure!
         smith-lock
         smith-restore
         smith-prune
         smith-update
         smith-remove
         smith-enable
         smith-disable
         smith-load
         smith-load-all
         smith-list
         smith-profile)
```

常用命令：

```text
:smith-list          查看所有插件的实时加载状态、触发方式与耗时
:smith-profile       按加载耗时降序展示性能剖析报告
:smith-load <name>   手动加载指定懒加载插件并执行其配置
:smith-update [name] 更新全部或指定插件
:smith-prune         卸载未在 init.scm 中声明的托管插件
:smith-lock          生成版本锁文件 smith-lock.scm
:smith-restore       按锁文件精确恢复所有插件提交
:smith-self-update   更新 smith.hx 自身
```

## 运行测试

```sh
python3 -m unittest discover -s tests -v
```
