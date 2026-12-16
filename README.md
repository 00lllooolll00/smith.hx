# smith.hx

面向 Helix（Steel 插件分支）的声明式插件管理器，基于 Steel 官方包管理器 [Forge](https://github.com/mattwparas/steel/tree/master/crates/forge)。

本仓库在原版 `kn66/smith.hx` 基础上内置了**自动按需懒加载（Zero-Config Lazy Loading）**与**启动性能优化**，无需手动罗列命令名即可显著降低 Helix 启动耗时。

## 核心特性

- **零手写自动按需懒加载**
  - 一行 `(smith-setup! #:lazy #true)` 即可全局开启按需加载，或对单个插件声明 `(lazy #true)`。
  - `smith` 会轻量扫描插件入口 `.scm`（以及 `(config ...)` 中 `require` 的子模块）的顶层 `(provide ...)`，自动提取可调用函数并过滤常量与宏，批量生成全局轻量命令桩（120+ 桩仅耗时 ~1 ms）。
  - 扫描结果持久化缓存在 `<helix-config>/steel/plugins/commands-cache.scm` 中，后续启动直接命中缓存、**零扫描、零写盘**；执行 `smith-update` / `smith-restore` / `smith-remove` 时自动失效缓存，也可通过 `:smith-refresh-cache` 手动刷新。
  - 首次触发命令或快捷键时，自动加载插件、执行 `(config ...)` 并透传全部参数，后续直接调用真实函数零开销。
- **多种声明式加载策略（支持任意顺序组合）**
  - **自动按需（`lazy`）**：无需手写 `(cmd ...)`，调用插件任意导出命令时加载。
  - **指定命令（`cmd`）**：需要精确控制时，可手动列出命令名覆盖自动扫描。
  - **事件触发（`event`）**：监听 Helix 钩子事件（如 `'document-opened`、`'post-insert-char`）并在首次触发时加载。
  - **首屏后延迟（`defer`）**：使用 `enqueue-thread-local-callback`（或延迟毫秒回调），让文件首屏瞬间打开，常驻 UI/后台插件在渲染后平滑加载。
  - **声明式开关（`enabled`）**：设为 `#false` 时跳过加载和快捷键绑定，同时保留声明状态，不会被 `smith-prune` 误卸载。
  - **智能入口识别**：支持 `(entry "file.scm")` 显式覆盖，并自动为 `foo.hx` 包名识别 `foo.scm` 入口。
- **启动 I/O 与加载优化**
  - 内存缓存 `registry.scm`，未变更时启动零写盘，消除 `smith-init` 二次重复加载。
- **实时状态与性能剖析**
  - `:smith-list` 展示所有插件的加载状态、触发方式与耗时。
  - `:smith-profile` 按加载耗时降序输出性能剖析报告。

## 环境要求

- 启用 Steel 支持编译的 Helix
- `PATH` 中可用的 `forge` 命令

## 安装

通过 Forge 直接安装：

```sh
forge pkg install --git https://github.com/00lllooolll00/smith.hx.git --force
```

或从本地克隆仓库安装：

```sh
forge install /path/to/smith.hx --force
```

## 快速上手（零手写按需加载）

在 Helix 的 `init.scm` 中，只需顶部开启 `(smith-setup! #:lazy #true)`，绝大多数插件**无需手写任何 `(cmd ...)`**：

```scheme
(require (only-in "smith.hx/smith.scm"
                  smith-setup!
                  smith-plugin
                  smith-prune
                  smith-init))

;; 一行开启全局自动按需懒加载（默认 #false 以保持向后兼容）
(smith-setup! #:lazy #true)

;; 1. 极简声明：自动扫描并缓存导出命令，按需加载
(smith-plugin "https://github.com/thomasschafer/smooth-scroll.hx.git")
(smith-plugin "https://github.com/thomasschafer/scooter.hx.git")
(smith-plugin "https://github.com/HeitorAugustoLN/showkeys.hx.git")

;; 2. 带配置与快捷键的按需插件：config 会延迟到首次加载时自动执行
(smith-plugin "https://github.com/Ra77a3l3-jar/forest.hx.git"
  (config
   (forest-configure! 'left #:ignore (list ".git" "target" "__pycache__"))
   (forest-set-style! 'mini))
  (bind
   ("normal" ("space" "e") ":forest-open")))

;; 3. 支持自动识别 config 中 require 的子模块导出命令（如 codesnap-menu）
(smith-plugin "https://github.com/Vyrnexis/codesnap.hx.git"
  (config
   (require (only-in "codesnap/codesnap-menu.scm" codesnap-menu))
   (codesnap-configure! #:theme "Dracula")))

;; 4. 常驻 UI / 后台服务插件：首屏渲染后延迟加载，不阻塞打开文件
(smith-plugin "https://github.com/Ra77a3l3-jar/moka.hx.git"
  (defer 10)
  (config
   (moka-bufferline-enable!)
   (moka-enable!)))

(smith-plugin "https://github.com/ivoronin/fresco.hx.git"
  (defer 50)
  (config (fresco-start!)))

;; 5. 事件触发懒加载
(smith-plugin "https://github.com/Xerxes-2/wakatime.hx.git"
  (event 'document-opened 'document-saved))

;; 6. 全局 lazy 模式下强制某插件启动立即加载
(smith-plugin "owner/must-load-now"
  (lazy #false))

;; 7. 临时禁用插件（保留安装状态，不被 smith-prune 清理）
(smith-plugin "https://github.com/mtul0729/helix-fcitx-focus.git"
  (enabled #false))

;; 同步声明、批量注册命令桩、保存缓存并调度延迟插件
(smith-init)
```

> 提示：如果不调用 `(smith-setup! #:lazy #true)`，默认行为与原版一致（立即加载）；你也可以只为个别较重的插件单独加上 `(lazy #true)` 来启用自动按需发现与懒加载。

## `smith-setup!` 全局选项

```scheme
(smith-setup! #:lazy #true          ; 默认 #false；设为 #true 时所有插件默认按需懒加载
              #:auto-discover #true) ; 默认 #true；自动扫描插件 (provide ...) 并缓存命令
```

## `smith-plugin` 子句参考

所有子句支持任意顺序组合：

| 子句 | 说明 |
| :--- | :--- |
| `(init form ...)` | 在安装/加载前直接在 `init.scm` 顶层作用域执行，不可引用插件导出 |
| `(config form ...)` | 延迟求值的配置代码；立即加载插件在启动时执行，懒加载/延迟插件在**首次加载完成后**执行一次 |
| `(bind (mode (keys ...) cmd) ...)` | 声明式全局快捷键，启动时注册；在懒加载模式下自动为 `":cmd"` 目标注册桩 |
| `(lazy #true \| #false)` | 显式开启或关闭懒加载；开启且未写 `(cmd ...)` 时自动扫描并缓存插件所有导出函数 |
| `(cmd name ...)` | 可选：显式指定懒加载命令名列表（覆盖自动扫描，用于精细控制） |
| `(event ev ...)` | 注册 Helix hook（如 `'document-opened`），首次触发时加载插件并执行配置 |
| `(defer)` / `(defer ms)` | 首屏渲染后调度加载；无参数或 `0` 走下一帧回调，正整数走延迟毫秒回调 |
| `(enabled expr)` | 布尔开关；`#false` 时跳过加载与绑定，但保留声明，不被 `smith-prune` 卸载 |
| `(entry "file.scm")` | 显式覆盖入口文件；也兼容原版四元组 `(source name entry [branch])` |

## Helix 交互命令

在 `helix.scm` 中导出所需函数后，即可在 Helix 命令行直接调用（注意 `smith-plugin` 是宏，无需在 `helix.scm` 中 `provide`）：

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
                  smith-profile
                  smith-refresh-cache))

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
         smith-profile
         smith-refresh-cache)
```

常用命令：

```text
:smith-list           查看所有插件的实时加载状态、触发方式与耗时
:smith-profile        按加载耗时降序展示性能剖析报告
:smith-refresh-cache  重新扫描所有插件并刷新 commands-cache.scm 缓存
:smith-load <name>    手动加载指定懒加载插件并执行其配置
:smith-update [name]  更新全部或指定插件（自动失效对应命令缓存）
:smith-prune          卸载未在 init.scm 中声明的托管插件
:smith-lock           生成版本锁文件 smith-lock.scm
:smith-restore        按锁文件精确恢复所有插件提交
:smith-self-update    更新 smith.hx 自身
```

## 存储文件

| 路径 | 用途 |
| :--- | :--- |
| `<helix-config>/steel/plugins/registry.scm` | 已托管插件元数据注册表 |
| `<helix-config>/steel/plugins/commands-cache.scm` | 自动扫描的插件导出命令缓存 |
| `<helix-config>/steel/plugins/smith-lock.scm` | 插件提交版本锁文件 |
| `<STEEL_HOME>/cogs/<package-name>/` | Forge 管理的实际插件代码目录 |

## 运行测试

```sh
python3 -m unittest discover -s tests -v
```
