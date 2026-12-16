"""测试 smith.hx 声明式插件管理器的懒加载、性能优化与完整生命周期。

运行方式：python3 -m unittest discover -s tests -v（需要 PATH 中存在 steel）。
"""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[1]


def write_helix_mocks(steel_home: Path, config_dir: Path) -> None:
    """在临时 STEEL_HOME 中创建轻量级 Helix 模块桩，便于脱离编辑器端到端测试 smith.scm。"""
    cogs = steel_home / "cogs"
    helix_dir = cogs / "helix"
    helix_dir.mkdir(parents=True, exist_ok=True)
    smith_dir = cogs / "smith.hx"
    smith_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(REPO_ROOT / "smith.scm", smith_dir / "smith.scm")

    init_scm_path = (config_dir / "init.scm").as_posix()
    steel_home_str = steel_home.as_posix()

    (helix_dir / "static.scm").write_text(
        f'''
(provide get-init-scm-path steel-home-location insert_string)
(define (get-init-scm-path) "{init_scm_path}")
(define (steel-home-location) "{steel_home_str}")
(define (insert_string s) s)
''',
        encoding="utf-8",
    )
    (helix_dir / "commands.scm").write_text(
        '''
(provide new goto-line)
(define (new) void)
(define (goto-line n) void)
''',
        encoding="utf-8",
    )
    (helix_dir / "editor.scm").write_text(
        '''
(provide register-hook set-scratch-buffer-name! __test-fire-hook! __test-hook-count)
(define *hooks* (hash))
(define (register-hook ev cb)
  (let ([prev (or (hash-try-get *hooks* ev) '())])
    (set! *hooks* (hash-insert *hooks* ev (append prev (list cb))))))
(define (__test-fire-hook! ev payload)
  (let ([cbs (or (hash-try-get *hooks* ev) '())])
    (for-each (lambda (cb) (cb payload)) cbs)))
(define (__test-hook-count ev)
  (length (or (hash-try-get *hooks* ev) '())))
(define (set-scratch-buffer-name! name) name)
''',
        encoding="utf-8",
    )
    (helix_dir / "misc.scm").write_text(
        '''
(provide set-warning!
         enqueue-thread-local-callback
         enqueue-thread-local-callback-with-delay
         __test-warnings
         __test-deferred-callbacks
         __test-run-deferred!)
(define *warnings* '())
(define *deferred* '())
(define (set-warning! msg)
  (set! *warnings* (append *warnings* (list msg))))
(define (enqueue-thread-local-callback cb)
  (set! *deferred* (append *deferred* (list (cons 0 cb)))))
(define (enqueue-thread-local-callback-with-delay ms cb)
  (set! *deferred* (append *deferred* (list (cons ms cb)))))
(define (__test-warnings) *warnings*)
(define (__test-deferred-callbacks) *deferred*)
(define (__test-run-deferred!)
  (let ([items *deferred*])
    (set! *deferred* '())
    (for-each (lambda (item) ((cdr item))) items)))
''',
        encoding="utf-8",
    )
    (helix_dir / "keymaps.scm").write_text(
        '''
(provide add-global-keybinding __test-bindings)
(define *bindings* '())
(define (add-global-keybinding binding)
  (set! *bindings* (append *bindings* (list binding))))
(define (__test-bindings) *bindings*)
''',
        encoding="utf-8",
    )


def install_fake_plugin(
    steel_home: Path,
    pkg_name: str,
    entry_file: str,
    code: str,
) -> Path:
    pkg_dir = steel_home / "cogs" / pkg_name
    entry_path = pkg_dir / entry_file
    entry_path.parent.mkdir(parents=True, exist_ok=True)
    entry_path.write_text(code, encoding="utf-8")
    return entry_path


class SmithLazyLoadingTests(unittest.TestCase):
    def run_steel_case(self, setup_fn, script_body: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory(prefix="smith-lazy-test-") as tmp:
            root = Path(tmp)
            steel_home = root / "steel_home"
            config_dir = root / "config"
            config_dir.mkdir(parents=True, exist_ok=True)
            write_helix_mocks(steel_home, config_dir)
            setup_fn(steel_home, config_dir)

            script = root / "case.scm"
            script.write_text(script_body, encoding="utf-8")
            env = os.environ.copy()
            env["STEEL_HOME"] = str(steel_home)
            result = subprocess.run(
                ["steel", str(script)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                env=env,
                timeout=30,
            )
            return result

    def test_lazy_cmd_event_defer_enabled_and_hx_entry(self):
        def setup(steel_home: Path, config_dir: Path):
            # 1. eager 插件：验证向后兼容且不会被重复加载
            install_fake_plugin(
                steel_home,
                "eager-plug",
                "eager-plug.scm",
                '''
(provide eager-count eager-cfg!)
(define *loads* 0)
(define *cfg* "none")
(set! *loads* (+ *loads* 1))
(define (eager-count) *loads*)
(define (eager-cfg! v) (set! *cfg* v))
(provide eager-state)
(define (eager-state) (list *loads* *cfg*))
''',
            )
            # 2. cmd 懒加载插件（带 .hx 名称但入口为 hover-window.scm）
            install_fake_plugin(
                steel_home,
                "hover-window.hx",
                "hover-window.scm",
                '''
(provide hover-open hover-cfg! hover-state)
(define *cfg* "unset")
(define (hover-cfg! v) (set! *cfg* v))
(define (hover-open arg) (string-append "HOVER:" *cfg* ":" arg))
(define (hover-state) *cfg*)
''',
            )
            # 3. lazy + bind 自动推断命令插件
            install_fake_plugin(
                steel_home,
                "bind-plug",
                "bind-plug.scm",
                '''
(provide bind-action)
(define (bind-action) "BIND-OK")
''',
            )
            # 4. event 懒加载插件
            install_fake_plugin(
                steel_home,
                "evt-plug",
                "evt-plug.scm",
                '''
(provide evt-cfg! evt-state)
(define *cfg* "no")
(define (evt-cfg! v) (set! *cfg* v))
(define (evt-state) *cfg*)
''',
            )
            # 5. defer 延迟加载插件（包含带引号符号与嵌套 hash 的配置，回归测试 Steel 引号保留）
            install_fake_plugin(
                steel_home,
                "defer-plug",
                "defer-plug.scm",
                '''
(provide defer-cfg! defer-state)
(define *cfg* #false)
(define (defer-cfg! #:mode [mode 'none] #:colors [colors (hash)])
  (set! *cfg* (list mode (hash-try-get colors 'normal))))
(define (defer-state) *cfg*)
''',
            )
            # 6. disabled 插件
            install_fake_plugin(
                steel_home,
                "off-plug",
                "off-plug.scm",
                '''
(provide off-loaded)
(define (off-loaded) #true)
''',
            )
            # 预写入 registry.scm（故意把 hover-window.hx 写为旧的 cog.scm 以测试自动升级入口）
            reg_dir = config_dir / "steel" / "plugins"
            reg_dir.mkdir(parents=True, exist_ok=True)
            (steel_home / "cogs" / "hover-window.hx" / "cog.scm").write_text(
                "(define package-name 'hover-window.hx)\n", encoding="utf-8"
            )
            (reg_dir / "registry.scm").write_text(
                '(("eager-plug" "https://github.com/u/eager-plug.git" "eager-plug.scm" #false #true) '
                '("hover-window.hx" "https://github.com/u/hover-window.hx.git" "cog.scm" #false #true) '
                '("bind-plug" "https://github.com/u/bind-plug.git" "bind-plug.scm" #false #true) '
                '("evt-plug" "https://github.com/u/evt-plug.git" "evt-plug.scm" #false #true) '
                '("defer-plug" "https://github.com/u/defer-plug.git" "defer-plug.scm" #false #true) '
                '("off-plug" "https://github.com/u/off-plug.git" "off-plug.scm" #false #true))\n',
                encoding="utf-8",
            )

        script = r'''
(require (only-in "smith.hx/smith.scm"
                  smith-plugin
                  smith-init
                  smith-loaded?
                  smith-load-time
                  smith-registry))
(require (only-in "helix/editor.scm" __test-fire-hook! __test-hook-count))
(require (only-in "helix/misc.scm" __test-warnings __test-deferred-callbacks __test-run-deferred!))
(require (only-in "helix/keymaps.scm" __test-bindings))

(define (assert-eq label actual expected)
  (unless (equal? actual expected)
    (error (string-append label ": expected " (to-string expected) ", got " (to-string actual)))))

(define *init-ran* #false)

(smith-plugin "https://github.com/u/eager-plug.git"
  (init (set! *init-ran* #true))
  (config (eager-cfg! "ready")))

(smith-plugin "https://github.com/u/hover-window.hx.git"
  (cmd "hover-open")
  (config (hover-cfg! "styled"))
  (bind ("normal" ("space" "k") ":hover-open")))

(smith-plugin "https://github.com/u/bind-plug.git"
  (lazy #true)
  (bind ("normal" ("space" "b") ":bind-action")))

(smith-plugin "https://github.com/u/evt-plug.git"
  (event 'document-opened)
  (config (evt-cfg! "event-configured")))

(smith-plugin "https://github.com/u/defer-plug.git"
  (defer 40)
  (config (defer-cfg! #:mode 'always #:colors (hash 'normal 'blue))))

(smith-plugin "https://github.com/u/off-plug.git"
  (enabled #false)
  (bind ("normal" ("space" "x") ":off-loaded")))

(smith-init)

;; 1. 启动阶段状态校验
(assert-eq "init ran" *init-ran* #true)
(assert-eq "eager loaded" (smith-loaded? "eager-plug") #true)
(assert-eq "eager state" (eval-string "(eager-state)") '(1 "ready"))
(assert-eq "eager timed" (number? (smith-load-time "eager-plug")) #true)

(assert-eq "hover not loaded yet" (smith-loaded? "hover-window.hx") #false)
(assert-eq "bind-plug not loaded yet" (smith-loaded? "bind-plug") #false)
(assert-eq "evt-plug not loaded yet" (smith-loaded? "evt-plug") #false)
(assert-eq "defer-plug not loaded yet" (smith-loaded? "defer-plug") #false)
(assert-eq "off-plug not loaded" (smith-loaded? "off-plug") #false)
(assert-eq "off-plug NOT pruned" (length (smith-registry)) 6)

;; 快捷键已注册（不包含 disabled 插件）
(assert-eq "keybindings count" (length (__test-bindings)) 2)

;; 2. 触发 cmd 懒加载（含 .hx 自动入口识别 + config 先行 + 参数透传）
(assert-eq "hover call 1" (eval-string "(hover-open \"doc\")") "HOVER:styled:doc")
(assert-eq "hover loaded now" (smith-loaded? "hover-window.hx") #true)
(assert-eq "hover call 2 direct" (eval-string "(hover-open \"again\")") "HOVER:styled:again")

;; 3. 触发 lazy + bind 自动推断命令
(assert-eq "bind-action call" (eval-string "(bind-action)") "BIND-OK")
(assert-eq "bind-plug loaded" (smith-loaded? "bind-plug") #true)

;; 4. 触发 event 钩子懒加载
(assert-eq "hook registered" (__test-hook-count 'document-opened) 1)
(__test-fire-hook! 'document-opened 1)
(assert-eq "evt-plug loaded" (smith-loaded? "evt-plug") #true)
(assert-eq "evt-plug configured" (eval-string "(evt-state)") "event-configured")

;; 5. 触发 defer 延迟队列
(assert-eq "deferred scheduled count" (length (__test-deferred-callbacks)) 1)
(assert-eq "deferred delay ms" (car (car (__test-deferred-callbacks))) 40)
(__test-run-deferred!)
(assert-eq "defer-plug loaded" (smith-loaded? "defer-plug") #true)
(assert-eq "defer-plug configured" (eval-string "(defer-state)") '(always blue))

(assert-eq "no warnings" (__test-warnings) '())
(displayln "ALL-CHECKS-PASSED")
'''
        result = self.run_steel_case(setup, script)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("ALL-CHECKS-PASSED", result.stdout)

    def test_unchanged_registry_skips_disk_write(self):
        def setup(steel_home: Path, config_dir: Path):
            install_fake_plugin(
                steel_home,
                "alpha",
                "alpha.scm",
                "(provide alpha-cmd)\n(define (alpha-cmd) \"ok\")\n",
            )
            reg_dir = config_dir / "steel" / "plugins"
            reg_dir.mkdir(parents=True, exist_ok=True)
            reg_file = reg_dir / "registry.scm"
            reg_file.write_text(
                '(("alpha" "https://github.com/u/alpha.git" "alpha.scm" #false #true))\n',
                encoding="utf-8",
            )
            # 设为 2020 年旧时间戳，若被重写 mtime 会改变
            os.utime(reg_file, (1577836800, 1577836800))
            self._reg_file = reg_file

        script = r'''
(require (only-in "smith.hx/smith.scm" smith-plugin smith-init smith-loaded?))
(smith-plugin "https://github.com/u/alpha.git" (cmd "alpha-cmd"))
(smith-init)
(when (smith-loaded? "alpha")
  (error "alpha should remain lazy"))
(displayln "NO-WRITE-OK")
'''
        with tempfile.TemporaryDirectory(prefix="smith-nowrite-test-") as tmp:
            root = Path(tmp)
            steel_home = root / "steel_home"
            config_dir = root / "config"
            config_dir.mkdir(parents=True, exist_ok=True)
            write_helix_mocks(steel_home, config_dir)
            setup(steel_home, config_dir)
            before_mtime = os.path.getmtime(self._reg_file)

            script_path = root / "case.scm"
            script_path.write_text(script, encoding="utf-8")
            env = os.environ.copy()
            env["STEEL_HOME"] = str(steel_home)
            result = subprocess.run(
                ["steel", str(script_path)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                env=env,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("NO-WRITE-OK", result.stdout)
            after_mtime = os.path.getmtime(self._reg_file)
            self.assertEqual(before_mtime, after_mtime, "registry.scm 不应在无变更时被重写")

    def test_missing_lazy_command_guards_against_infinite_recursion(self):
        def setup(steel_home: Path, config_dir: Path):
            install_fake_plugin(
                steel_home,
                "broken",
                "broken.scm",
                "(provide other-fn)\n(define (other-fn) 1)\n",
            )
            reg_dir = config_dir / "steel" / "plugins"
            reg_dir.mkdir(parents=True, exist_ok=True)
            (reg_dir / "registry.scm").write_text(
                '(("broken" "https://github.com/u/broken.git" "broken.scm" #false #true))\n',
                encoding="utf-8",
            )

        script = r'''
(require (only-in "smith.hx/smith.scm" smith-plugin smith-init))
(smith-plugin "https://github.com/u/broken.git" (cmd "nonexistent-cmd"))
(smith-init)
(with-handler
  (lambda (err)
    (let ([msg (to-string err)])
      (unless (string-contains? msg "was not provided after loading plugin")
        (error (string-append "unexpected error: " msg)))
      (displayln "RECURSION-GUARD-OK")))
  (eval-string "(nonexistent-cmd)")
  (error "expected lazy recursion guard error"))
'''
        result = self.run_steel_case(setup, script)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("RECURSION-GUARD-OK", result.stdout)

    def test_entry_override_manual_load_and_profile_output(self):
        def setup(steel_home: Path, config_dir: Path):
            install_fake_plugin(
                steel_home,
                "custom-pkg",
                "sub/entry.scm",
                '''
(provide custom-cfg! custom-run)
(define *flag* "init")
(define (custom-cfg! v) (set! *flag* v))
(define (custom-run a b) (string-append *flag* ":" a "+" b))
''',
            )
            install_fake_plugin(
                steel_home,
                "idle-pkg",
                "idle-pkg.scm",
                "(provide idle-cmd)\n(define (idle-cmd) \"idle\")\n",
            )
            reg_dir = config_dir / "steel" / "plugins"
            reg_dir.mkdir(parents=True, exist_ok=True)
            (reg_dir / "registry.scm").write_text(
                '(("custom-pkg" "https://github.com/u/custom-pkg.git" "sub/entry.scm" #false #true) '
                '("idle-pkg" "https://github.com/u/idle-pkg.git" "idle-pkg.scm" #false #true))\n',
                encoding="utf-8",
            )

        script = r'''
(require (only-in "smith.hx/smith.scm"
                  smith-plugin
                  smith-init
                  smith-load
                  smith-loaded?
                  smith-list
                  smith-profile))

(smith-plugin "https://github.com/u/custom-pkg.git"
  (entry "sub/entry.scm")
  (cmd "custom-run")
  (config (custom-cfg! "ok")))

(smith-plugin "https://github.com/u/idle-pkg.git"
  (cmd "idle-cmd"))

(smith-init)

;; 手动 smith-load 也应运行延迟的 config
(smith-load "custom-pkg")
(unless (smith-loaded? "custom-pkg")
  (error "custom-pkg should be loaded"))
(unless (equal? (eval-string "(custom-run \"x\" \"y\")") "ok:x+y")
  (error "custom-run mismatch"))
(when (smith-loaded? "idle-pkg")
  (error "idle-pkg should still be lazy"))

;; 确保 smith-list 与 smith-profile 可无报错执行
(smith-list)
(smith-profile)
(displayln "PROFILE-AND-ENTRY-OK")
'''
        result = self.run_steel_case(setup, script)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PROFILE-AND-ENTRY-OK", result.stdout)


if __name__ == "__main__":
    unittest.main()
