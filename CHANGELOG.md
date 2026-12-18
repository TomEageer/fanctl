# Changelog · 更新日志

All notable changes, grouped by major version. Detailed per-release notes live on the
[Releases page](https://github.com/TomEageer/fanctl/releases); every version remains
available as a git tag.

按大版本归纳的更新记录。单版详情见 [Releases 页面](https://github.com/TomEageer/fanctl/releases)，所有版本的 git tag 均保留。

---

## 2.8.0 — Holding control on M3/M4 · 拿稳 M3/M4 的风扇控制权

**EN**
- **Root fix for "fans ramp up, suddenly stop, machine cooks, repeat" on M3/M4.** macOS's thermal manager (`thermalmonitord`) guards the fan keys on this generation: a plain write of `F%dMd=1` appears to succeed, then is taken back minutes later (mode reads `3`, target `0`, fans stop). `smcfan` now sets the `Ftst` unlock flag before taking manual mode and clears it — after restoring the mode keys — when handing fans back, the same sequence exelban/stats uses. Machines without the key (M5) are unaffected. Field data from a Mac15,7 that motivated this: 676 engages and 236 "system holds fan control" events in 10 days; in one captured episode the fans sat at 0 RPM for 205 s while the CPU went from 51 °C to 76 °C.
- **The daemon no longer lies about being in control.** After a reclaim it kept `manual=True`, kept integrating, logged "engage"/RPM lines for writes that had failed, and reported "Smart Control · 5349 RPM" while the fans were stopped. Ownership is now reconciled every tick (one `smcfan status` call), failed writes clear the controller state, the status file says `degraded`, and re-engagement happens in the same tick instead of after up to 60 s plus a back-off that grew to 180 s (now capped at 60 s, with a cool-off if control keeps being reclaimed).
- **"Restore System Control" now sticks.** It used to be silently cancelled by unplugging the charger once (the battery branch reset the override) and by any daemon restart or reboot. Pause is persisted; the daemon also re-checks that the hardware really is back in system hands. Manual speed survives battery/sleep but deliberately not a restart.
- **Quitting the menu bar app hands the fans back** (new `appquit` / `applaunch` verbs; a setting keeps the old headless behaviour).
- **Commands are consumed first thing every tick**, including during back-off and on battery. Previously the UI was dead for as long as the system held the fans.
- **Command channel self-repair.** The daemon enforces `root:admin 0770` on the command directory at startup and the installer no longer relies on `install -d` (which leaves an existing directory's group untouched). A wrong group meant every UI action was dropped without any error.
- Installer/uninstaller scripts no longer trust the caller's `PATH` or exported shell functions.
- **Temperature watchdog.** With the thermal manager yielded, a stalled sampler would have left the fans frozen at the last written speed. The sampler is now read with a timeout and fans are handed back after 30 s without data.
- Fewer processes per tick: AC detection and power share one `ioreg` call (no more `pmset` every 3 s); fan speed and mode come from one `smcfan status` call. Log rotation keeps the previous file instead of truncating. `status.json` carries the daemon version so the app can tell when the service needs updating.
- Tests: `make test` — 49 offline cases against simulated hardware, including a mock SMC backend for `smcfan` that models M1/M2, strict and lazy M3/M4, and M5. Verified on MacBook Pro M3 (Mac15,7), macOS 27.2.1: before the fix a 20-minute capture showed the fans taken away for 46% of the time (three episodes of 146–213 s at 0 RPM, CPU peaking at 80.5 °C); after it, 20 minutes at the same load with zero reclaims, mode held at manual throughout, CPU peaking at 62.4 °C. Other M3/M4 models have not been tested.

**中文**
- **根治 M3/M4 上"风扇转起来→突然停转→机器发烫→再转起来"的循环。** 这一代机型的系统热管理（`thermalmonitord`）保护着风扇键：直接写 `F%dMd=1` 看起来成功，几分钟后被收回（模式读出 `3`、目标转速 `0`、风扇停转）。`smcfan` 现在接管前先置 `Ftst` 解锁标志，交还时先还模式键、再清标志，做法与 exelban/stats 一致；没有该键的机型（M5）不受影响。促成这次修复的真机数据（Mac15,7）：10 天里 676 次接管、236 次"系统持有风扇控制"；抓到的一段里风扇 0 转持续 205 秒，CPU 从 51°C 升到 76°C。
- **守护进程不再谎报"我在控制"。** 被收回后旧版仍认为自己在手动控制、积分照常累加、写失败也照记"engage/转速"日志，风扇停着却对外报告"智能调速 · 5349 转"。现在每拍对账（一次 `smcfan status`），写失败即清空控制器状态，状态文件如实报告 `degraded`，并在发现的同一拍重新接管（旧版最长 60 秒才发现，退避还会涨到 180 秒；现上限 60 秒，反复被收回时暂歇）。
- **"恢复系统调度"真的生效了。** 旧版拔一次电源就被悄悄取消（电池分支无条件清掉了暂停），服务重启/电脑重启也会取消。暂停现在落盘保存，并会复核硬件确实已回到系统手里。手动定速在电池/睡眠后保留，但有意不跨重启保留。
- **退出菜单栏应用即交还风扇**（新增 `appquit` / `applaunch` 指令；可在设置里改回"退出后继续后台控温"）。
- **每拍第一件事就是取指令**，退避期和电池期间也一样。旧版在系统持有风扇期间界面完全没反应。
- **命令通道自修复。** 守护进程启动时强制把命令目录纠正为 `root:admin 0770`，安装脚本也不再依赖 `install -d`（它不会改已存在目录的属组）。属组不对时，界面上的所有操作都会被静默丢弃。
- 安装/卸载脚本不再信任调用方的 `PATH` 与导出的同名 shell 函数。
- **温度断流看门狗。** 系统热管理让出之后，采样器一旦卡住，风扇就会定格在最后写入的转速。现在带超时读取，30 秒没有温度数据即把风扇交还系统。
- 每拍少起进程：是否插电与功耗共用一次 `ioreg`（不再每 3 秒跑一次 `pmset`），转速与模式合并为一次 `smcfan status`。日志超限改为轮转保留上一份。`status.json` 带上服务版本，应用据此提示更新后台服务。
- 测试：`make test`，49 个离线用例，含一个模拟 SMC 后端（M1/M2、严格/宽松两种 M3/M4、M5）。已在 MacBook Pro M3（Mac15,7）、macOS 27.2.1 上验证：修复前抓取 20 分钟，46% 的时间风扇被系统收走（三段 146–213 秒 0 转，CPU 最高 80.5°C）；修复后同等负载 20 分钟零次被收回，全程保持手动档，CPU 最高 62.4°C。其他 M3/M4 机型尚未实测。

## 2.7.1 — M5 Max fan control · M5 Max 控扇适配

**EN**
- Probe the legacy `F%dMd` mode key first and use `F%dmd` only when the legacy key is absent. Monitoring, manual control, and restoring automatic control use the same discovered key; firmware-owned modes remain protected.
- Include `mode_key` in `smcfan probe` output and let the daemon use it for ownership checks and backoff diagnostics instead of assuming `F0Md`.
- Verified on MacBook Pro M5 Max (Mac17,6), macOS 27.0.1. Regression coverage exercises loss and reacquisition of control, plus firmware override protection, for both key variants. Other M5 models have not been tested.
- Restoring automatic control now still attempts the write when reading the mode key fails (e.g. the SMC briefly locking fan keys after wake). It is the safety path on exit and should not give up just because a read failed.
- Thanks to [@Zixiaobowen](https://github.com/Zixiaobowen) for the M5 Max fix (#1) — the project's first outside contribution.

**中文**
- 优先探测旧版 `F%dMd` 模式键，仅在该键不存在时使用 `F%dmd`；监控、手动调速和恢复自动控制均使用探测到的同一个键，保留系统接管模式的保护。
- `smcfan probe` 输出 `mode_key`，守护进程据此进行控制权检测和退避诊断，不再固定读取 `F0Md`。
- 已在 MacBook Pro M5 Max（Mac17,6）、macOS 27.0.1 上验证；回归测试覆盖两种键名下的控制权丢失、重新接管和系统保护。其他 M5 机型尚未实测。
- 恢复自动控制时，即使读取模式键失败（如唤醒后 SMC 短时锁定风扇键）也照样尝试写入。这是退出时的安全兜底，不能因为读不到就放弃交还控制权。
- 感谢 [@Zixiaobowen](https://github.com/Zixiaobowen) 贡献 M5 Max 适配（#1），这是本项目第一个外部贡献。

## 2.6 — Equilibrium-map feedforward · 平衡转速映射前馈

**EN**
- **Root fix for "temperature held, fans still pinned at max"**: the feedforward mapped whole-system watts through a single linear gain, and at high power (62 W) the commanded baseline exceeded the fan's physical maximum — a saturated feedforward leaves the PI no downward authority (the integrator must accumulate hundreds of RPM of negative bias before touching the real output, which an oscillating load never allows). Replaced with a **per-profile equilibrium-RPM map** learned at power knots (10/20/35/55/80 W): interpolated between knots, slope-extended beyond, initialized from the old linear gain so behavior is identical at upgrade time. Steady-state learning now migrates the integral into the two bracketing knots (weight-squared-normalized so the command stays continuous), with a direction-aware monotone projection. The feedforward is additionally capped at `fanMax − 600` — it can never saturate the actuator again, which also un-blocks learning in the high-power band (previously impossible while pinned).
- **Control panel: language and temperature-unit rows overlapped** (2.6.2): the 2.5.0 unit picker was placed at the language row's exact frame coordinates; the language row now sits on its own line and everything below shifted down accordingly.
- **Charging power excluded from the thermal reading** (2.6.1): `SystemPowerIn` is adapter input and includes battery charging — 30 W+ during fast charge, none of which reaches the heatsink. Plugging in after a drained meeting pushed the reading to 62 W and the feedforward toward max RPM on a near-idle machine (live capture: 54 W input, 50.4 W charging, true thermal ≈ 8.7 W). The daemon now parses charge current × voltage from the same ioreg call and subtracts 90 % of it (the remaining ~10 % is real conversion heat); the UI shows charging separately as "⚡ N W".
- **Thermal model fit quality gates**: degenerate fits were being published (T_amb pinned at the 10 °C search bound, residual RMS 47 W) and fed the heat-produced/removed chart. Fits are now rejected — with a logged reason — when coefficients leave physical range, T_amb lands on a search bound, or RMS exceeds 15 W.
- Verified by 20 offline checks importing the real daemon module: init-equivalence with the old formula, saturation repro, convergence to a known equilibrium in simulation, command continuity (Δ = 0.00 RPM), monotonicity, serialization round-trip, and the fit gate rejecting synthetic degenerate data while recovering exact parameters from clean data.

**中文**
- **根治"温度压住了、风扇还钉在满转"**：前馈原是"整机瓦数 × 单一线性增益"，高功耗（62 W）时算出的基线超过风扇物理上限——前馈一旦饱和，PI 就失去下调权威（积分要先攒出数百转的负差才碰得到实际输出，振荡负载下永远攒不齐）。改为**按功率锚点（10/20/35/55/80 W）逐档学习的平衡转速映射**：锚点间插值、末端顺斜率延伸，初值取自旧线性增益（升级瞬间行为不变）。稳态学习把积分迁进相邻两锚点（权重平方和归一，保证指令连续），单调投影顺着学习方向做。前馈另加 `fanMax − 600` 硬上限——永不吃满执行器，也让高功率段的学习从此可行（旧版满转饱和时该段从未被修正过）。
- **控制面板语言行与温度单位行重叠**（2.6.2）：2.5.0 加温度单位选择器时直接复用了语言行的坐标，两行完全叠在一起；现语言行独立成行，其下元素相应下移。
- **充电功率不再计入温控口径**（2.6.1）：`SystemPowerIn` 是适配器输入、含电池充电功率——快充时 30W+，一瓦都不经过散热片。开会耗完电插回电源后，读数被顶到 62W、前馈在近乎空闲的机器上把风扇往满转拉（实测：输入 54W，其中充电 50.4W，真实发热口径仅 8.7W）。daemon 现从同一次 ioreg 调用解析充电电流×电压并减去其 90%（余下 ~10% 是真实的转换发热）；界面上充电功率以"⚡ N W"单独标注。
- **热模型拟合质量门禁**：退化解曾被照常发布（环境温度钉在 10 °C 搜索下界、残差 RMS 47 W）并喂给产热/散热对比图。现在系数越界、环境温度贴搜索边界、或 RMS 超 15 W 的拟合一律拒绝并记录原因。
- 由 20 项导入真实模块的离线检查验证：与旧公式的初始等价性、饱和复现、仿真收敛到已知平衡点、指令连续（Δ = 0.00 RPM）、单调性、序列化往返、以及门禁拒绝合成退化数据/从干净数据精确还原参数。

## 2.5 — Units & honest diagnostics · 单位与诚实的诊断

**EN**
- Celsius / Fahrenheit follows the system preference (2.5.0).
- **Stale first frame fix** (2.5.2): opening the menu "suddenly" showed the history chart squeezed left with a blank right edge for a few seconds — `menuWillOpen` triggered a reload while the menu window was not yet visible, so the visibility guard silently swallowed it and the first frame drew the previous session's cache (switching the time window "fixed" it because that path forces a redraw). Explicit refresh points now bypass the guard. The README gains a real-data load-response chart (from the daemon's own 3-second telemetry, light/dark aware) and a downloads badge.
- **Accurate takeover notice** (2.5.1): the warning shown when the SMC holds fan control claimed it "usually happens after wake" — log correlation against `pmset -g log` disproved that (takeovers occurred with no sleep for two days, at 52–55 °C, while manual control succeeded at the same temperatures minutes later). The real trigger is rapid `F0Md` mode-key flips, e.g. reinstalling the background service several times in a row. The notice is now short, cause-neutral, and no longer stretches the menu; the daemon logs the actual `F0Md` value on every rejection for future forensics.

**中文**
- 摄氏 / 华氏跟随系统偏好（2.5.0）。
- **图表首帧陈旧修复**（2.5.2）：菜单"突然打开"的头几秒，历史曲线挤在左侧、右侧空一截——根因是 `menuWillOpen` 触发刷新时菜单窗口尚未可见，被 reload 的可见性守卫静默吞掉，首帧画的是上一次打开的旧缓存（切换时间窗因走 forceRedraw 而"恢复"）。显式刷新点改为绕过守卫。README 新增满负载实测响应图（daemon 3 秒遥测真实数据、深浅色自适应）与下载量徽章。
- **接管提示修正**（2.5.1）：SMC 收回风扇控制时的警告原写着"通常发生在唤醒后"——与 `pmset -g log` 对照证伪（整机两天未睡眠、52–55°C 时段照样接管，且几分钟后同温度手动控制成功）。真实触发是 `F0Md` 模式键短时高频翻转（如连续多次重装后台服务）。提示改为简短、不预设归因的文案，不再撑宽菜单；daemon 在每次写入被拒时记录 `F0Md` 实际值，便于后续取证。

## 2.7 — Below the vendor minimum · 低于标称最低转速

**EN**
- The SMC's advertised minimum (2317 RPM on the developer's M4 Pro) is advisory, not enforced — measured: writing 1300/1800 tracks exactly, writing 0 stops both fans, and 800/1000 both settle at ~1050 RPM, the true physical spin floor. Fanctl can now use that range.
- Opt-in setting **Allow low speed and full stop**. Entry is gated on thermal headroom (8 °C below target), no rising trend and light load; exit needs only 4 °C of margin, so any warmth returns the fans to the normal range at once.
- The gap between 0 and the spin floor is a dead zone the fan cannot hold, so commands landing inside it snap to one end; stopping and starting bypass slew limiting, which has no physical meaning for a fan that is stationary.
- With the setting on, the daemon keeps control instead of handing back at low temperature — macOS's own floor is the vendor minimum, so releasing would forfeit the whole feature.

**中文**
- SMC 标称的最低转速（本机 M4 Pro 为 2317）只是建议值、固件并不强制——实测写 1300/1800 精确跟随，写 0 两扇完全停转，写 800/1000 均稳在 ~1050（风扇真实的物理最低转速）。现在这段区间可用了。
- 新增可选设置「允许低转速与停转」。进入需要温度低于目标 8°C、无上升趋势且负载轻；退出只需 4°C 裕度，一旦升温立即回到常规区间。
- 0 与起转门限之间是风扇无法维持的死区，指令落入其中一律吸附到两端；停转与起转跳过斜率限制——对静止的风扇做限速没有物理意义。
- 开启后守护进程在低温时不再交还系统：macOS 自身的下限就是厂商标称值，交还等于放弃该能力。

## 2.4 — Support & footprint · 赞赏与资源占用

**EN**
- In-app Support window (Alipay / WeChat QR, one-click-copy crypto addresses, external links), driven by a bundled `donate.json` so unconfigured entries stay hidden.
- Bilingual `DONATE.md`, GitHub Sponsor button config, README badges quoting **measured** footprint numbers.
- **Menu CPU 33.2 % → 2.5 %**: profiling showed all CPU inside AppKit's vImage blur — reassigning identical menu text still dirties the item and forces macOS to re-blur the whole translucent backdrop. All UI text now goes through change-detecting setters; the chart skips redraws without new samples; history parsing became incremental; timers are invalidated before re-creation and gated on window visibility.

**中文**
- 应用内「赞赏支持」窗口（支付宝/微信二维码、加密货币地址一键复制、外部链接），内容由随包的 `donate.json` 驱动，未配置的条目自动隐藏。
- 双语 `DONATE.md`、GitHub 赞助按钮配置、README 实测徽章。
- **菜单 CPU 33.2% → 2.5%**：剖析发现 CPU 全在 AppKit 的 vImage 模糊上——重写内容相同的菜单文字仍会标脏，逼使 macOS 重算整块毛玻璃背景。现在所有界面文本走「不变不写」；图表无新样本不重绘；历史改增量解析；定时器创建前必销毁并按可见性门禁。

## 2.3 — Reliability under real-world conditions · 真实环境下的可靠性

**EN**
- **Root cause of recurring SMC lockouts**: the fan *mode* key accepts only 0/1 and was being rewritten on every speed update (~20×/min). Hammering it puts the SMC into a system-owned override state (`F0Md` reads 3) that rejects all writes. The mode key is now read before writing and changed only when necessary; target RPM continues to be written freely.
- Monitoring decoupled from control: when fan control is unavailable, temperature and power keep being recorded and the temperature curve stays continuous — only the RPM/cooling series breaks.
- A zero RPM reading no longer counts as a failure (fans legitimately stop); only rejected writes do.
- Errors surface as localized, actionable text instead of internal backoff messages.
- Feedforward gated by temperature margin: whole-system watts include display, peripherals and charging losses that never reach the heatsink, so power alone was over-driving the fans. Spin-down also widens as thermal headroom grows.

**中文**
- **查明 SMC 反复被锁的根因**：风扇模式键只接受 0/1，而此前每次设定转速都会重写它（约每分钟 20 次）。高频重写会把 SMC 顶进系统接管状态（`F0Md` 读出 3），此后所有写入被拒。现在模式键先读后写、仅在必要时改动；目标转速键照常高频写。
- 监控与控制解耦：风扇控制不可用时，温度与功耗照常记录，温度曲线保持连续，仅转速/散热曲线断口。
- 转速读到 0 不再判定为故障（风扇本就可能停转），只有写入被拒才算。
- 错误以可操作的本地化文案呈现，取代内部退避信息。
- 前馈受温度裕度调制：整机功耗含屏幕、外设与充电损耗，并不进散热片，纯按瓦数拉转速会过冲；降速斜率随温度富余放宽。

## 2.2 — Per-machine thermal model · 按机型学习的热模型

**EN**
- Machine-keyed priors (`hw.model`) ship as defaults and are refined per machine by weakly-weighted regression: new installs are useful within a minute and converge to the actual chassis over time; a machine change discards the learned model.
- Heat capacity fixed at the machine prior instead of fitted — it is not identifiable from noisy closed-loop derivatives, and free fitting produced non-physical negative values that blocked convergence.
- SMC exponential backoff; launchd throttle raised; startup probe retries before declaring "no fans".
- No placeholder zeros: samples without a valid reading are not recorded and curves break across gaps.
- Centripetal Catmull-Rom spline replaces uniform parameterization, which overshot and self-intersected at near-vertical transitions.

**中文**
- 按 `hw.model` 匹配出厂先验作为默认值，再以弱先验权重按机器实测修正：新机第一分钟即可用，用得越久越贴合本机；换机器自动丢弃重学。
- 热容改为取机型先验而非自由拟合——闭环噪声导数下它不可辨识，自由求解会得到非物理负值并卡死收敛。
- SMC 指数退避；launchd 重启节流提高；启动探测失败先重试再判定「无风扇」。
- 不再用 0 冒充数据：无有效读数不记录，曲线在缺口处断开。
- 曲线改用向心参数化 Catmull-Rom，修复近垂直跳变处过冲自交（曲线「向后回勾」）。

## 2.1 — Physical thermal model · 物理热模型

**EN**
- Replaced the arbitrary power axis with an identified physical model: at steady state `W = h(rpm)·(T_die − T_amb)`, where `h(rpm) = k0 + k1·(rpm/1000)` [W/°C] is a fixed property of the machine. The daemon accumulates sufficient statistics with a forgetting factor and solves for the coefficients and ambient temperature.
- The chart plots heat produced against heat removed on a shared watt axis: the solid line above the dashed one literally means the machine is cooling down.

**中文**
- 用辨识出的物理模型取代此前假定的功耗刻度：稳态下 `产热 = h(转速) × (芯片温度 − 环境温度)`，其中 `h(转速) = k0 + k1·(转速/1000)`（W/°C）是本机固有属性。守护进程以带遗忘因子的充分统计量在线累积并求解系数与环境温度。
- 图表改为产热量与散热量同轴对比：实线在虚线之上即表示正在降温。

## 2.0 — Security hardening & fail-safe · 安全加固与失效保护

**EN**
- Executables moved to a root-owned directory and ownership-verified before every run (`/usr/local/bin` is user-writable on Homebrew systems — a root daemon executing from there was a local privilege-escalation surface).
- Runtime files moved off `/tmp`; the command channel became a `root:admin 0770` directory; all daemon writes use `O_NOFOLLOW`.
- Boot-time restore daemon returns fan control to macOS at every startup, covering SIGKILL / panic / power loss; the daemon reconciles hardware state during preflight.
- Uninstaller ships inside the app with a menu entry — GUI installs were previously impossible to fully remove.
- Fan range probed per machine instead of hardcoded; per-profile learned gains; battery mode reports null instead of frozen values.
- Update progress window gained a Cancel button; the silent daily check no longer steals focus; a leaked `URLSession` was fixed.

**中文**
- 可执行体迁至 root 独占目录并在每次运行前校验归属（Homebrew 系统上 `/usr/local/bin` 用户可写，root 守护从中执行构成本地提权面）。
- 运行时文件迁出 `/tmp`；命令通道改为 `root:admin 0770` 目录；守护进程所有写入使用 `O_NOFOLLOW`。
- 新增开机恢复服务，每次开机把风扇交还系统，覆盖 SIGKILL / 内核崩溃 / 断电；守护启动时与硬件状态对账。
- 卸载器随 App 分发并提供菜单入口——此前 GUI 安装的用户无法完整卸载。
- 风扇量程按机型探测；每档性格独立学习增益；电池模式回报空值而非冻结的旧数据。
- 更新进度窗增加取消按钮；每日静默检查不再抢焦点；修复 `URLSession` 泄漏。

## 1.x — From first control loop to a shipping app · 从控制回路到成品应用

**EN**
- Control: power feedforward + PI with back-calculation anti-windup, trend damping, power-spike preemption, asymmetric slew limiting, and three selectable profiles (Quiet / Balanced / Cool) with a real noise ceiling on Quiet.
- Interface: menu bar temperature (later two rows with power), temperature/RPM history chart with mode-coloured bands and a time-range selector, dual-dot speed control, standalone control panel, app icon, eight languages with an in-app switcher.
- Distribution: self-contained drag-and-drop app bundling the SMC tool, daemon and sensor reader; one-click privileged install; GitHub Releases auto-update with a progress window; single-instance guard.

**中文**
- 控制：功耗前馈 + 带抗饱和反算的 PI、趋势阻尼、功耗突增预压制、非对称斜率限制，以及三档可选性格（安静 / 均衡 / 凉爽），安静档带真实噪音天花板。
- 界面：菜单栏温度（后为温度+功耗双行）、按模式着色的温度/转速历史曲线与时间窗选择、双点转速控件、独立控制面板、应用图标、八种语言与应用内切换。
- 分发：自包含的拖装即用 App（内含 SMC 工具、守护进程与传感器读取器）、一键授权安装、基于 GitHub Releases 的自动更新与进度窗、单实例守卫。
