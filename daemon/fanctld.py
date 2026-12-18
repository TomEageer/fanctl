#!/usr/bin/env python3
"""
fanctld — Apple Silicon smart fan control daemon
智能风扇温控守护进程：功耗前馈 + PI 反馈（抗饱和）+ 趋势阻尼 + 稳态自学习。

Control strategy 控制策略:
  Feedforward 前馈: time-averaged system power (≈ heat output) maps to a baseline
    RPM, scaled per profile — fans react to load before temperature moves.
  PI feedback 反馈: proportional + integral on (temp - target), with back-calculation
    anti-windup covering BOTH the output clamp and the slew-rate limiter.
  Trend damping 趋势阻尼: pushes back only while temperature is actively rising.
  Learning 自学习: at steady state the integral's standing bias migrates into the
    feedforward gain (per profile, persisted).

Security 安全:
  * executables live in a root-owned directory; ownership is verified before use
  * status/history/command files live under a root-owned runtime dir, never /tmp
  * command channel is a root:admin 0770 directory + strict verb whitelist
  * all writes use O_NOFOLLOW

Fail-safe 失效保护:
  * hardware state is reconciled to system control at startup
  * every exit path restores system fan control
  * a separate boot-time restore daemon covers SIGKILL / panic / power loss
"""
import grp
import json
import os
import re
import select
import signal
import stat
import subprocess
import sys
import time

VERSION = "2.8.0"            # 随 status.json 上报；菜单栏应用据此判断服务是否需要更新
LIBEXEC = "/usr/local/libexec/fanctl"
RUNDIR = "/usr/local/var/fanctl"
SMCFAN = LIBEXEC + "/smcfan"
MACMON = next((p for p in (LIBEXEC + "/macmon", "/opt/homebrew/bin/macmon")
               if os.path.exists(p)), LIBEXEC + "/macmon")
LOG = "/var/log/fanctl.log"
STATUS = RUNDIR + "/status.json"
CMDDIR = RUNDIR + "/cmd"
CMD = CMDDIR + "/cmd"
HISTORY = RUNDIR + "/history.jsonl"
MODEL = RUNDIR + "/model.json"
IOREG = "/usr/sbin/ioreg"

HIST_KEEP = 2400            # 修剪后保留的样本数（约 2 小时 @3s）
HIST_TRIM_AT = 4800
FAN_MIN_DEFAULT = 2000.0    # 探测失败时的保守回退值
FAN_MAX_DEFAULT = 7000.0

KI_BASE = 6.0
WRITE_BAND = 75.0
POWER_HOLD = 60.0           # 功耗读数失效时沿用上一有效值的时长（秒）
FF_GAIN_MIN = 60.0
FF_GAIN_MAX = 200.0
FF_GAIN_DEFAULT = 110.0
LEARN_RATE = 0.02
# 前馈平衡转速映射：单一线性增益在高功耗段必然外推过冲——整机瓦数里屏幕/外设/
# 电源损耗不进散热片、且占比随功率变化，62W 时线性外推的基线甚至超过满转。
# 改为按功率锚点学习"守住目标所需的平衡转速"：锚点间插值、末端顺斜率延伸；
# 每档独立（目标温度不同，平衡转速不可共用），锚点初值取自该档原线性增益，
# 稳态自学习逐锚点修正。
FF_KNOTS_W = (10.0, 20.0, 35.0, 55.0, 80.0)
FF_DELTA_MAX = 12000.0
# 前馈永不吃满执行器：给 PI 反馈留出下调权威。前馈一旦饱和越过满转，积分必须
# 先攒出数百转的负差才碰得到实际输出，振荡负载下永远攒不齐——表现为"温度已经
# 压住、风扇仍钉在满转"。
FF_HEADROOM = 600.0
# 扩展低转速区间（低于厂商标称最低转速，含完全停转）。
# 2026-09-19 实测（M4 Pro 14"，F0Mn 标称 2317）：固件并不强制该下限——
#   写 1300 → 实际 1300；写 1800 → 1800（精确跟随）
#   写 800 / 1000 → 均稳在 ~1050（风扇物理最低转速）
#   写 0 → 两扇完全停转，轻载下温度不升反降
# 因此 0 与 spin_floor 之间是死区：指令落在其中必须吸附到两端之一，
# 否则风扇会在"停转/起转"之间反复抖动。进出低转区带迟滞，温度一回升立即退出。
LOW_SPIN_FRAC = 0.45        # 物理最低转速估计 ≈ 标称最低 × 0.45（本机 2317→1042，实测 ~1050）
LOW_SPIN_ABS = 700.0        # 估计值的绝对下限，防某些机型标称值过低
LOW_MARGIN_ON = 8.0         # 温度低于「目标−此值」才允许进入低转区
LOW_MARGIN_OFF = 4.0        # 温度回升到「目标−此值」立即退出（迟滞）
LOW_POWER_MAX = 30.0        # 功耗高于此值不进低转区，留足散热余量
RELEASE_HOLD = 24           # 连续 N 拍低温才交还系统（~72s）
BATT_POLL = 30
MODE_REASSERT = 20          # 暂停/手动档每 N 拍复核一次硬件状态
# 拿不到控制权时的退避。模式键读出 3 = macOS 热管理（thermalmonitord）持有风扇，
# M3/M4 上要先置 Ftst 解锁（smcfan 内部完成）。解锁也失败才会走到这里：指数退避，
# 但上限压到 60 秒——旧版线性涨到 180 秒，期间风扇停在系统给的最低转速、温度
# 80°C 也只能干等（2026-12 本机日志实锤）。
SMC_BACKOFF_BASE = 5.0
SMC_BACKOFF_MAX = 60.0
# 温度断流看门狗：我们持有风扇（且已让系统热管理让出）时，如果温度数据断了，
# 风扇会停在最后一次写入的转速上、没有任何人在看温度。超时即交还系统。
SENSOR_TIMEOUT = 30.0
MACMON_READ_TIMEOUT = 15.0
RECLAIM_BURST = 4           # 一分钟内被系统收回这么多次 → 暂歇
RECLAIM_COOLDOWN = 30.0
# 睡眠唤醒：macOS 在唤醒时收回风扇控制权（F0Md 归 0 且短时拒绝用户写入）。
# 这是正常过渡而非故障——检测到时间跳变即判定唤醒，礼让一段时间再接管。
WAKE_GAP = 120.0            # 相邻控制拍间隔超过此值即视为刚从睡眠恢复
WAKE_GRACE = 45.0           # 唤醒后让系统自行稳定的等待时间
LOCK_ESCALATE = 600.0       # 持续这么久仍拿不到控制权，才升级为"需要重启"

# 调速性格：quiet 有噪音天花板 / balanced 压住上升徐徐落温 / cool 尽快压下再回落保持
PROFILES = {
    # ff_margin: 前馈的温度裕度——温度低于 (目标−裕度) 时前馈完全不发力，
    #            越接近目标越放开。避免"功耗高但温度压得住"时无谓地冲高转速。
    "quiet":    dict(target=58.0, kp=45.0,  ki=4.0, kd=200.0, up=(100.0, 200.0, 350.0),
                     down=100.0, spike=25.0, ff_scale=0.70, cap_frac=0.75, ff_margin=10.0),
    "balanced": dict(target=55.0, kp=70.0,  ki=6.0, kd=300.0, up=(150.0, 300.0, 500.0),
                     down=120.0, spike=45.0, ff_scale=1.00, cap_frac=1.00, ff_margin=8.0),
    "cool":     dict(target=48.0, kp=130.0, ki=8.0, kd=450.0, up=(300.0, 500.0, 800.0),
                     down=150.0, spike=60.0, ff_scale=1.25, cap_frac=1.00, ff_margin=5.0),
}

state = {
    "manual": False, "rpm": 0.0, "written": 0.0, "integ": 0.0, "cool": 0,
    "override": None, "temp": 0.0, "power": 0.0, "act": 0, "err": None,
    "w_slow": 0.0, "w_ff": 0.0, "temps": [], "trend": 0.0, "last_temp": None,
    "profile": "balanced", "gains": {}, "model_dirty": False, "model_saved": 0.0,
    "fan_min": FAN_MIN_DEFAULT, "fan_max": FAN_MAX_DEFAULT, "fans": 0,
    "fan_mode_key": None,
    "ticks": 0, "hist_n": 0, "watts_good": None, "tm": None, "machine": None,
    "low_range": False, "in_low": False,
    # override: None=智能 / "pause"=交还系统 / "custom"=手动定速（目标在 custom_rpm）
    # paused_by: "user"=用户点的 / "quit"=菜单栏应用退出造成的（应用再启动时自动恢复）
    "custom_rpm": 0.0, "paused_by": None, "mode_hw": None, "reclaims": 0,
}
macmon_proc = None
macmon_buf = b""


# ---------------------------------------------------------------- 基础设施

def log(msg):
    try:
        if os.path.exists(LOG) and os.path.getsize(LOG) > 1 << 20:
            os.replace(LOG, LOG + ".1")      # 留一份上一轮，清空会把排障线索全丢掉
        with open(LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%F %T"), msg))
    except OSError:
        pass


def write_file_safe(path, data, mode=0o644):
    """O_NOFOLLOW 写入，绝不跟随符号链接（防 root 写被投毒的路径）。"""
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW
    fd = os.open(path, flags, mode)
    try:
        os.fchmod(fd, mode)
        os.write(fd, data.encode())
    finally:
        os.close(fd)


def append_file_safe(path, data, mode=0o644):
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW
    fd = os.open(path, flags, mode)
    try:
        os.write(fd, data.encode())
    finally:
        os.close(fd)


def verify_executable(path):
    """执行前校验：必须是 root 拥有的普通文件，且不可被非 root 写。"""
    try:
        st = os.lstat(path)
    except OSError:
        return "missing: " + path
    if not stat.S_ISREG(st.st_mode):
        return "not a regular file: " + path
    if st.st_uid != 0:
        return "not owned by root: " + path
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        return "group/world writable: " + path
    d = os.path.dirname(path)
    try:
        dst = os.lstat(d)
    except OSError:
        return "missing dir: " + d
    if dst.st_uid != 0 or dst.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        return "insecure directory: " + d
    return None


# ---------------------------------------------------------------- SMC 访问

def smcfan(*args):
    try:
        return subprocess.run([SMCFAN, *args], capture_output=True, text=True, timeout=10)
    except Exception as e:
        log("smcfan error: %s" % e)
        return None


def probe_fans():
    """读取本机风扇数量与转速量程（机型自适应，替代硬编码）。"""
    r = smcfan("probe")
    if not r or r.returncode != 0:
        return False
    mode_key = re.search(r"fan0\b[^\n]*\bmode_key=(F0(?:Md|md))\b", r.stdout)
    if not mode_key:
        return False
    state["fan_mode_key"] = mode_key.group(1)
    m = re.search(r"fans=(\d+)", r.stdout)
    state["fans"] = int(m.group(1)) if m else 0
    lo = re.search(r"min=([0-9.]+)", r.stdout)
    hi = re.search(r"max=([0-9.]+)", r.stdout)
    if lo and hi and float(hi.group(1)) > float(lo.group(1)) > 0:
        state["fan_min"] = float(lo.group(1))
        state["fan_max"] = float(hi.group(1))
    return state["fans"] > 0


def read_fan_field(key):
    r = smcfan("get", key)
    if r and r.returncode == 0:
        m = re.search(r"value=([0-9.]+)", r.stdout)
        if m:
            return float(m.group(1))
    return None


def smc_manual_mode():
    v = read_fan_field(state["fan_mode_key"])
    return None if v is None else int(v) == 1


def read_smc_status():
    """一次 smcfan 调用取回 (fan0 实际转速, fan0 模式)。读不到的项为 None。"""
    r = smcfan("status")
    if not r or r.returncode != 0:
        return None, None
    m = re.search(r"fan0\b[^\n]*\bactual=(-?[0-9.]+)[^\n]*\bmode=(-?\d+)", r.stdout)
    if not m:
        return None, None
    act, mode = float(m.group(1)), int(m.group(2))
    return (act if act >= 0 else None), (mode if mode >= 0 else None)


def set_auto(reason=""):
    r = smcfan("auto")
    ok = bool(r) and r.returncode == 0
    if state["manual"] or not ok:
        log("released to system control %s%s" % (reason, "" if ok else " — RESTORE FAILED: %s"
            % ((r.stderr or "").strip() if r else "smcfan did not run")))
    state.update(manual=False, rpm=0.0, written=0.0, integ=0.0, cool=0,
                 trend=0.0, last_temp=None)
    return ok


def smc_backoff(reason):
    """写入失败退避。持续失败常见两类：①睡眠唤醒后 SMC 短时锁定风扇键（写入返回 -126）；
    ②模式键短时间被高频翻转（如服务反复重启，每次重启=交还+接管各写一次）触发
    SMC 保护态（模式读出 3）。均无法由软件立即解除：前者稍候自动恢复，后者多为一两分钟
    内自愈、持续过久需重启整机；期间仍继续温度监控。（2026-08-08 实证：整机两天未睡眠、
    温度 52-55°C 时段照样出现 F0Md=3，与唤醒无关、与温度高低无关，与重启频率强相关）"""
    n = state["smc_fails"] = state.get("smc_fails", 0) + 1
    wait = min(SMC_BACKOFF_BASE * (2 ** (n - 1)), SMC_BACKOFF_MAX)
    state["smc_until"] = time.time() + wait
    if state.get("smc_first_fail") is None:
        state["smc_first_fail"] = time.time()
    stuck = time.time() - state["smc_first_fail"]
    mode = read_fan_field(state["fan_mode_key"])
    # 分级：刚开始拿不到控制权多半是唤醒/系统临时接管，属正常；持续十分钟才算真故障
    state["err"] = ("fan_control_locked" if stuck > LOCK_ESCALATE
                    else "fan_control_yield")
    if n <= 3 or n % 20 == 0:
        log("fan write rejected (%s), %s=%s, backing off %.0fs (fail #%d, stuck %.0fmin)"
            % (reason, state["fan_mode_key"], mode, wait, n, stuck / 60))


def smc_ok():
    return time.time() >= state.get("smc_until", 0.0)


def lost_control():
    """硬件已不在我们手里：内部状态必须跟着认账。旧版这里不清 manual，于是系统
    收回风扇后守护进程还以为自己在以 5349 转控温，积分一路累加、状态一直报"智能
    调速中"，实际风扇是 1350 转、CPU 80°C。"""
    state.update(manual=False, rpm=0.0, written=0.0, integ=0.0, trend=0.0,
                 last_temp=None, cool=0)


def write_rpm(rpm):
    if not smc_ok():
        return False
    r = smcfan("set", str(int(rpm)))
    if r and r.returncode == 3:              # 系统持有且解锁失败：不与之硬抢
        n = state["smc_fails"] = state.get("smc_fails", 0) + 1
        if state.get("smc_first_fail") is None:
            state["smc_first_fail"] = time.time()
        state["smc_until"] = time.time() + min(SMC_BACKOFF_BASE * (2 ** (n - 1)),
                                               SMC_BACKOFF_MAX)
        state["err"] = ("fan_control_locked"
                        if time.time() - state["smc_first_fail"] > LOCK_ESCALATE
                        else "fan_control_yield")
        lost_control()
        if n <= 2 or n % 20 == 0:
            log("system holds fan control (%s=%s) — standing by (fail #%d)"
                % (state["fan_mode_key"], read_fan_field(state["fan_mode_key"]), n))
        return False
    if r and r.returncode == 0:
        if "unlock=ftst" in (r.stdout or ""):
            log("fan control unlocked via Ftst (thermal manager yielded)")
        state["written"] = rpm
        state["manual"] = True
        state["smc_fails"] = 0
        state["smc_first_fail"] = None
        state["err"] = None
        return True
    lost_control()
    smcfan("auto")               # 可能写到一半（模式已改、转速没写进去）：尽力还给系统
    smc_backoff("write %d rpm" % rpm)
    return False


# ---------------------------------------------------------------- 传感器

CHARGE_HEAT_FRACTION = 0.1   # 充电功率中最终留在机内变成热的比例（转换损耗），其余存进电池


def parse_battery_power(out):
    """解析 ioreg AppleSmartBattery 文本 → (整机输入功率 W, 充电功率 W)。
    Amperage 为有符号毫安（放电时以 64 位补码打印成大整数）。"""
    m = re.search(r'"SystemPowerIn"\s*=\s*(\d+)', out)
    sys_in = int(m.group(1)) / 1000.0 if m else None
    ma = re.search(r'"Amperage"\s*=\s*(\d+)', out)
    mv = re.search(r'"Voltage"\s*=\s*(\d+)', out)
    charge = 0.0
    if ma and mv:
        amp = int(ma.group(1))
        if amp >= 1 << 63:
            amp -= 1 << 64
        if amp > 50:                     # >50mA 才算在充电（滤噪声）
            charge = amp * int(mv.group(1)) / 1e6
    return sys_in, charge


def read_battery_text(max_age=2.0):
    """ioreg AppleSmartBattery 文本，带极短缓存：同一拍里"是否插电"与"功耗"共用一次调用。"""
    cached = state.get("batt_txt")
    if cached and time.time() - cached[1] < max_age:
        return cached[0]
    out = subprocess.run([IOREG, "-rn", "AppleSmartBattery"],
                         capture_output=True, text=True, timeout=10).stdout
    state["batt_txt"] = (out, time.time())
    return out


def read_power_watts():
    """温控口径功耗：整机输入减去充电功率的入库部分。
    SystemPowerIn 是适配器输入，含电池充电功率——那部分能量存进电池并不发热，
    快充时高达 30W+，若按原值喂前馈会把充电当发热拉转速（2026-08-08 实锤：
    插回电源后前馈被 62W 读数顶到满转，其中 ~32W 是充电）。"""
    try:
        out = read_battery_text()
        sys_in, charge = parse_battery_power(out)
        state["charge_w"] = charge
        if sys_in and sys_in > 0:
            w = max(0.0, sys_in - charge * (1.0 - CHARGE_HEAT_FRACTION))
            state["watts_good"] = (w, time.time())
            return w
    except Exception:
        pass
    held = state["watts_good"]          # 遥测间歇失效：短时间沿用上次有效值
    if held and time.time() - held[1] < POWER_HOLD:
        return held[0]
    return None


def on_ac_power():
    """是否接着外部电源。读 AppleSmartBattery 的 ExternalConnected；没有电池的机型
    （Mac mini / Studio）读不到该键，按插电处理。判定失败同样按插电，宁多转不少转。"""
    try:
        m = re.search(r'"ExternalConnected"\s*=\s*(Yes|No)', read_battery_text(max_age=0.0))
        return m is None or m.group(1) == "Yes"
    except Exception:
        return True


# ---------------------------------------------------------------- 热模型辨识
#
# 动态能量守恒（不要求稳态，每个采样点都可用）：
#     C·dT/dt = P_in − h(rpm)·(T − T_amb)
#   其中 h(rpm) = k0 + k1·(rpm/1000)  [W/°C]  是本机固有散热能力曲线
#         C                            [J/°C] 是等效热容（解释温度滞后）
# 整理成线性回归：
#     P = C·(dT/dt) + k0·T + k1·(r·T) − k0·T_amb − k1·T_amb·r
#   特征 x = [dTs, T, r·T, 1, r]（dTs = dT/dt×100 做数值缩放），θ = [Cs, A, B, E, D]
#   则 C = Cs·100, k0 = A, k1 = B, T_amb = −E/A
# 用带遗忘因子的充分统计量在线累积，随积灰/散热垫/季节自适应。

TM_DECAY = 0.9995         # 每样本对历史统计量的遗忘因子（半衰期约 1400 样本 ≈ 1.2 小时）
TM_REFIT_EVERY = 40
TM_MIN_SAMPLES = 120      # 约 6 分钟连续数据
TM_RIDGE = 1e-5
TM_DIM = 5
TM_RMS_MAX = 15.0         # 残差门槛（W）：超过说明模型没解释数据，属退化解不发布
TM_AMB_LO, TM_AMB_HI = 10.0, 40.0   # 环境温度一维搜索范围；解贴边界=退化，拒绝
# 关于可辨识性：闭环下转速由温度决定，(T) 与 (r·T) 高度共线，k0/k1/T_amb 的"拆分"
# 长期偏斜。实测（合成数据）表明这不影响我们真正使用的量——工作区间内的散热功率
# h·ΔT 预测误差约 4%。曾评估过叠加正弦抖动做持续激励：只有幅度大到 ±330 RPM 才
# 能显著改善拆分，那个幅度人耳可闻，得不偿失，故不采用；日常的手动定速/切换性格/
# 最大转速已提供足够的天然激励。


def machine_id():
    try:
        return subprocess.run(["/usr/sbin/sysctl", "-n", "hw.model"],
                              capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception:
        return "unknown"


def machine_prior():
    """本机先验：优先查表，未知机型按风扇数与量程推算（风扇越多/转速越高散热越强）。"""
    mid = state.get("machine") or machine_id()
    if mid in MACHINE_PRIORS:
        return MACHINE_PRIORS[mid]
    cap, k0, k1 = TM_PRIOR_GENERIC
    scale = max(1.0, state.get("fans", 1)) * (state.get("fan_max", 7000.0) / 7826.0)
    return (cap, k0 * scale, k1 * scale)


def tm_init():
    return {"S": [[0.0] * TM_DIM for _ in range(TM_DIM)], "b": [0.0] * TM_DIM, "syy": 0.0,
            "n": 0.0, "since_fit": 0, "k0": None, "k1": None, "tamb": None,
            "cap": None, "rms": None}


def tm_features(temp, rpm, dtemp_dt):
    r = rpm / 1000.0
    return [dtemp_dt * 100.0, temp, r * temp, 1.0, r]


def tm_add(temp, rpm, watts, dtemp_dt):
    tm = state["tm"]
    x = tm_features(temp, rpm, dtemp_dt)
    for i in range(TM_DIM):
        for j in range(TM_DIM):
            tm["S"][i][j] = tm["S"][i][j] * TM_DECAY + x[i] * x[j]
        tm["b"][i] = tm["b"][i] * TM_DECAY + x[i] * watts
    tm["syy"] = tm["syy"] * TM_DECAY + watts * watts
    tm["n"] = tm["n"] * TM_DECAY + 1.0
    tm["since_fit"] += 1


def solve_lin(S, b, dim):
    """高斯消元（部分主元 + 岭正则），奇异返回 None。"""
    m = [[S[i][j] + (TM_RIDGE if i == j else 0.0) for j in range(dim)] + [b[i]] for i in range(dim)]
    for c in range(dim):
        p = max(range(c, dim), key=lambda r: abs(m[r][c]))
        if abs(m[p][c]) < 1e-12:
            return None
        m[c], m[p] = m[p], m[c]
        for r in range(dim):
            if r == c:
                continue
            f = m[r][c] / m[c][c]
            for k in range(c, dim + 1):
                m[r][k] -= f * m[c][k]
    return [m[i][dim] / m[i][i] for i in range(dim)]


def tm_project(a):
    """把 5 维统计量投影成"给定环境温度 a"下的 3 参正规方程。
    特征: f = [dTs, (T − a), r·(T − a)]，天然满足 h·ΔT 的物理约束。"""
    S, b = state["tm"]["S"], state["tm"]["b"]
    G = [[0.0] * 3 for _ in range(3)]
    G[0][0] = S[0][0]
    G[0][1] = G[1][0] = S[0][1] - a * S[0][3]
    G[0][2] = G[2][0] = S[0][2] - a * S[0][4]
    G[1][1] = S[1][1] - 2 * a * S[1][3] + a * a * S[3][3]
    G[1][2] = G[2][1] = S[1][2] - a * S[1][4] - a * S[3][2] + a * a * S[3][4]
    G[2][2] = S[2][2] - 2 * a * S[2][4] + a * a * S[4][4]
    c = [b[0], b[1] - a * b[3], b[2] - a * b[4]]
    return G, c


# 弱先验（物理量级）：闭环下转速与温度共线，靠先验稳住不可辨识方向
# 出厂先验 + 每机自学：不同芯片/机身（M1~M4、Pro/Max、14"/16"）散热能力差异很大，
# 无法用一套常数覆盖。策略是按机型给一个物理量级合理的先验作为起点，实测数据以弱
# 先验权重逐步覆盖它——新机第一分钟就有可用模型，用得越久越贴合这台机器的真实情况
# （积灰、散热垫、季节变化都会被持续跟踪）。先验按 hw.model 匹配，未知机型按风扇
# 数量与转速量程推算。
MACHINE_PRIORS = {                # hw.model → (C/100, k0, k1)
    "Mac16,8":  (2.0, 0.21, 0.10),   # MacBook Pro 14" M4 Pro（本机实测辨识）
    "Mac16,7":  (2.0, 0.21, 0.10),   # MacBook Pro 14" M4 Pro/Max
    "Mac16,6":  (2.0, 0.21, 0.10),   # MacBook Pro 14" M4 Max
    "Mac16,5":  (2.4, 0.26, 0.12),   # MacBook Pro 16" M4 Max
    "Mac16,1":  (1.6, 0.18, 0.09),   # MacBook Pro 14" M4
    "Mac15,3":  (1.6, 0.18, 0.09),   # MacBook Pro 14" M3
    "Mac15,7":  (2.0, 0.21, 0.10),   # MacBook Pro 14" M3 Pro/Max
    "Mac15,9":  (2.4, 0.26, 0.12),   # MacBook Pro 16" M3 Max
    "Mac14,5":  (2.0, 0.21, 0.10),   # MacBook Pro 14" M2 Pro/Max
    "Mac14,6":  (2.4, 0.26, 0.12),   # MacBook Pro 16" M2 Pro/Max
    "MacBookPro18,3": (2.0, 0.21, 0.10),   # 14" M1 Pro/Max
    "MacBookPro18,1": (2.4, 0.26, 0.12),   # 16" M1 Pro/Max
    "Mac14,12": (2.6, 0.30, 0.14),   # Mac mini M2 Pro
    "Mac16,11": (2.6, 0.30, 0.14),   # Mac mini M4 Pro
}
TM_PRIOR_GENERIC = (2.0, 0.15, 0.08)
TM_PRIOR_W = (3.0, 0.02, 0.02)    # 逐参数先验权重：热容强先验，散热系数交给数据


def tm_solve_at(a, cap_s):
    """给定环境温度 a 与已知热容，解 [k0, k1] 与残差平方和。
    热容在闭环噪声下不可辨识（自由求解会得到非物理的负值），因此固定为机型先验，
    作为已知量从方程左边移除：y' = P − C·dT/dt，再对 y' 做二参回归。"""
    S, b, tm = state["tm"]["S"], state["tm"]["b"], state["tm"]
    # 特征 f1 = T − a = x1 − a·x3, f2 = r·T − a·r = x2 − a·x4
    G = [[0.0, 0.0], [0.0, 0.0]]
    G[0][0] = S[1][1] - 2 * a * S[1][3] + a * a * S[3][3]
    G[0][1] = G[1][0] = S[1][2] - a * S[1][4] - a * S[3][2] + a * a * S[3][4]
    G[1][1] = S[2][2] - 2 * a * S[2][4] + a * a * S[4][4]
    # Σf·y' = Σf·y − C·Σf·x0
    c = [b[1] - a * b[3] - cap_s * (S[1][0] - a * S[3][0]),
         b[2] - a * b[4] - cap_s * (S[2][0] - a * S[4][0])]
    prior = machine_prior()
    n = max(tm["n"], 1.0)
    lam = [TM_PRIOR_W[1] * n, TM_PRIOR_W[2] * n]
    A = [[G[i][j] + (lam[i] if i == j else 0.0) for j in range(2)] for i in range(2)]
    rhs = [c[0] + lam[0] * prior[1], c[1] + lam[1] * prior[2]]
    th = solve_lin(A, rhs, 2)
    if not th:
        return None
    syy2 = tm["syy"] - 2 * cap_s * b[0] + cap_s * cap_s * S[0][0]
    sse = syy2
    for i in range(2):
        sse -= 2 * th[i] * c[i]
        for j in range(2):
            sse += th[i] * th[j] * G[i][j]
    return th, max(sse, 0.0)


def tm_fit():
    """剖面似然：环境温度一维搜索，内层解析求 [k0,k1]，热容取机型先验。"""
    tm = state["tm"]
    if tm["n"] < TM_MIN_SAMPLES:
        return
    cap_s = machine_prior()[0]
    best = None
    a = TM_AMB_LO
    while a <= TM_AMB_HI:
        r = tm_solve_at(a, cap_s)
        if r:
            th, sse = r
            if th[0] > 0 and th[1] > 0 and (best is None or sse < best[1]):
                best = ((th, a), sse)
        a += 0.5
    if best is None:
        return
    (th, tamb), sse = best
    k0, k1 = th
    rms = (sse / max(tm["n"], 1.0)) ** 0.5
    # 质量门禁：退化解一旦发布会喂给 UI 的产热/散热对比与 diss 估算
    #（曾出现 T_amb 钉在搜索下界 10°C、rms 47W 仍被发布的实例）
    reason = None
    if not (0.02 <= k0 <= 5.0 and 0.01 <= k1 <= 3.0):
        reason = "coeffs out of range (k0=%.3f k1=%.3f)" % (k0, k1)
    elif tamb <= TM_AMB_LO + 0.5 or tamb >= TM_AMB_HI - 0.5:
        reason = "T_amb pinned at search bound (%.1f°C)" % tamb
    elif rms > TM_RMS_MAX:
        reason = "residual too large (rms=%.1fW)" % rms
    if reason:
        tm["rej"] = tm.get("rej", 0) + 1
        if tm["rej"] <= 2 or tm["rej"] % 30 == 0:
            log("thermal model fit rejected: %s (n=%.0f, #%d)" % (reason, tm["n"], tm["rej"]))
        return
    tm["rej"] = 0
    tm.update(k0=k0, k1=k1, tamb=tamb, cap=cap_s * 100.0, rms=rms)
    log("thermal model: h=%.3f+%.3f·(rpm/1000) W/°C, T_amb=%.1f°C (C=%.0f prior), "
        "rms=%.1fW, n=%.0f" % (k0, k1, tamb, tm["cap"], tm["rms"], tm["n"]))


def tm_dissipation(temp, rpm):
    """当前转速与温度下的散热功率（W）。模型未收敛时用机型先验估算（标记 prior）。"""
    tm = state["tm"]
    if not temp:
        return None
    if tm["k0"] is None:
        _, k0, k1 = machine_prior()
        return max(0.0, (k0 + k1 * (rpm / 1000.0)) * (temp - 25.0))
    return max(0.0, (tm["k0"] + tm["k1"] * (rpm / 1000.0)) * (temp - tm["tamb"]))


def tm_required_rpm(watts, target):
    """稳态守住目标温度所需的转速；模型未就绪或物理上不可达返回 None。"""
    tm = state["tm"]
    if tm["k0"] is None or tm["k1"] <= 0:
        return None
    dt = max(target - tm["tamb"], 5.0)
    return max(0.0, (watts / dt - tm["k0"]) / tm["k1"] * 1000.0)


# ---------------------------------------------------------------- 模型持久化

def spin_floor():
    """风扇能维持旋转的最低转速估计；低于它只能是 0（停转）。"""
    return max(LOW_SPIN_ABS, state["fan_min"] * LOW_SPIN_FRAC)


def prof():
    return PROFILES[state["profile"]]


def ff_gain():
    return state["gains"].get(state["profile"], FF_GAIN_DEFAULT)


def ff_map():
    """当前档的平衡转速映射（各锚点相对 fan_min 的 Δrpm，未乘 ff_scale）。
    惰性初始化自该档线性增益，保证升级瞬间行为与旧版一致。"""
    maps = state.setdefault("ffmap", {})
    m = maps.get(state["profile"])
    if not m:
        g = ff_gain()
        m = [max(0.0, (w - 8.0) * g) for w in FF_KNOTS_W]
        maps[state["profile"]] = m
    return m


def ff_delta(w):
    """插值求功耗 w 的前馈 Δrpm：低于首锚按比例缩，超出末锚顺末段斜率延伸。"""
    m = ff_map()
    ks = FF_KNOTS_W
    if w <= 8.0:
        return 0.0
    if w <= ks[0]:
        return m[0] * (w - 8.0) / (ks[0] - 8.0)
    for i in range(len(ks) - 1):
        if w <= ks[i + 1]:
            f = (w - ks[i]) / (ks[i + 1] - ks[i])
            return m[i] + (m[i + 1] - m[i]) * f
    slope = (m[-1] - m[-2]) / (ks[-1] - ks[-2])
    return m[-1] + (w - ks[-1]) * slope


def ff_learn(w, corr):
    """把 corr（rpm，ff_scale 口径）按插值权重迁进相邻锚点，并保持映射单调不减。"""
    m = ff_map()
    ks = FF_KNOTS_W
    d = corr / max(prof()["ff_scale"], 0.1)
    if w <= ks[0]:
        m[0] += d
    elif w >= ks[-1]:
        m[-1] += d
    else:
        for i in range(len(ks) - 1):
            if w <= ks[i + 1]:
                f = (w - ks[i]) / (ks[i + 1] - ks[i])
                # 权重平方和归一：让 w 处的插值恰好移动 d（保积分回代的指令连续）
                norm = (1.0 - f) ** 2 + f ** 2
                m[i] += d * (1.0 - f) / norm
                m[i + 1] += d * f / norm
                break
    for i in range(len(m)):
        m[i] = max(0.0, min(FF_DELTA_MAX, m[i]))
    # 单调投影（更高功耗不可能需要更低的平衡转速）须顺着学习方向做：
    # 下修时只把下方锚点往下带、上修时只把上方锚点往上带——反向钳位会抵消学习
    if corr < 0:
        for i in range(len(m) - 2, -1, -1):
            m[i] = min(m[i], m[i + 1])
    else:
        for i in range(1, len(m)):
            m[i] = max(m[i], m[i - 1])


def load_model():
    if state["tm"] is None:
        state["tm"] = tm_init()
    try:
        with open(MODEL) as f:
            m = json.load(f)
    except (OSError, ValueError):
        return
    if m.get("machine") and m["machine"] != state["machine"]:
        log("machine changed (%s → %s) — relearning thermal model"
            % (m["machine"], state["machine"]))
        state["tm"] = tm_init()
        return
    tmj = m.get("thermal")
    if isinstance(tmj, dict) and tmj.get("S"):
        S, b = tmj.get("S"), tmj.get("b")
        ok = (isinstance(S, list) and len(S) == TM_DIM
              and all(isinstance(r, list) and len(r) == TM_DIM for r in S)
              and isinstance(b, list) and len(b) == TM_DIM)
        if ok:
            try:
                state["tm"].update(S=S, b=b, n=float(tmj["n"]),
                                   syy=float(tmj.get("syy", 0.0)))
                tm_fit()
            except (KeyError, TypeError, ValueError):
                state["tm"] = tm_init()
        else:
            log("thermal stats shape changed (%s→%s) — relearning" %
                (len(S) if isinstance(S, list) else "?", TM_DIM))
    gains = m.get("gains")
    if isinstance(gains, dict):          # 每档独立增益（目标温度不同，不可共用）
        for k, v in gains.items():
            if k in PROFILES:
                state["gains"][k] = max(FF_GAIN_MIN, min(FF_GAIN_MAX, float(v)))
    ffmap = m.get("ffmap")
    if isinstance(ffmap, dict):          # 平衡转速映射（v2.6+），逐档校验后载入
        for k, v in ffmap.items():
            if (k in PROFILES and isinstance(v, list) and len(v) == len(FF_KNOTS_W)
                    and all(isinstance(x, (int, float)) for x in v)):
                state.setdefault("ffmap", {})[k] = [
                    max(0.0, min(FF_DELTA_MAX, float(x))) for x in v]
    elif isinstance(m.get("ff_gain"), (int, float)):   # v1.9 及更早的单值格式
        g = max(FF_GAIN_MIN, min(FF_GAIN_MAX, float(m["ff_gain"])))
        state["gains"]["balanced"] = g
    if m.get("profile") in PROFILES:
        state["profile"] = m["profile"]
    if isinstance(m.get("low_range"), bool):
        state["low_range"] = m["low_range"]
    # 只恢复"暂停"：用户让它别管风扇，重启服务/重启电脑后也不该自作主张重新接管。
    # 手动定速不跨重启保留——一个被遗忘的低转速设定不应该在重启后悄悄生效。
    if m.get("override") == "pause":
        state["override"] = "pause"
        state["paused_by"] = m.get("paused_by") if m.get("paused_by") in ("user", "quit") else "user"
    log("model loaded: profile=%s gains=%s" % (state["profile"], state["gains"]))


def save_model(force=False):
    now = time.time()
    if not force and (not state["model_dirty"] or now - state["model_saved"] < 300):
        return
    try:
        os.makedirs(RUNDIR, exist_ok=True)
        write_file_safe(MODEL, json.dumps({
            "gains": {k: round(v, 2) for k, v in state["gains"].items()},
            "ffmap": {k: [round(x, 1) for x in v]
                      for k, v in state.get("ffmap", {}).items()},
            "profile": state["profile"], "updated": now, "machine": state["machine"],
            "low_range": state["low_range"],
            "override": "pause" if state["override"] == "pause" else None,
            "paused_by": state["paused_by"] if state["override"] == "pause" else None,
            "thermal": {"S": state["tm"]["S"], "b": state["tm"]["b"],
                        "syy": state["tm"]["syy"], "n": state["tm"]["n"],
                        "dim": TM_DIM}}))
        state["model_dirty"] = False
        state["model_saved"] = now
    except OSError:
        pass


# ---------------------------------------------------------------- IPC

def write_status(mode):
    append_history(mode)
    live = mode != "battery"             # 电池模式不采样：温度/功耗置空，UI 显示 —
    try:
        payload = {
            "ver": VERSION,
            "mode": mode,
            "pausedBy": state["paused_by"] if state["override"] == "pause" else None,
            "temp": round(state["temp"], 1) if live else None,
            "power": round(state["power"], 1) if live else None,
            "rpm": (int(state["custom_rpm"]) if state["override"] == "custom"
                    else int(state["rpm"]) if state["manual"] else None),
            "act": (state["act"] if state["act"] > 0 or (live and state.get("act_known"))
                    else None),
            "profile": state["profile"],
            "fanMin": int(state["fan_min"]), "fanMax": int(state["fan_max"]),
            "lowRange": state["low_range"], "inLow": state["in_low"],
            "spinFloor": int(spin_floor()),
            "fans": state["fans"], "err": state["err"],
            # UI 用它把功耗折合成"守住当前目标温度所需的转速"，两线才可直接比较
            "ffGain": round(ff_gain() * prof()["ff_scale"], 1),
            "target": prof()["target"],
            "tmSamples": int(state["tm"]["n"]), "tmNeed": TM_MIN_SAMPLES,
            "tmLearned": state["tm"]["k0"] is not None,
            "machine": state["machine"],
            # 正在充电时报充电功率（W），UI 加 ⚡ 标注；不充为 null
            "chargeW": (round(state["charge_w"], 1)
                        if live and state.get("charge_w", 0.0) > 1.0 else None),
            "thermal": ({"k0": round(state["tm"]["k0"], 4),
                         "k1": round(state["tm"]["k1"], 4),
                         "tamb": round(state["tm"]["tamb"], 1),
                         "cap": round(state["tm"]["cap"] or 0, 0),
                         "n": int(state["tm"]["n"])}
                        if state["tm"]["k0"] is not None else None),
            "diss": (round(d, 1) if (d := tm_dissipation(state["temp"], state["act"])) else None),
            "ts": time.time(),
        }
        write_file_safe(STATUS + ".tmp", json.dumps(payload))
        os.replace(STATUS + ".tmp", STATUS)
    except OSError:
        pass


def append_history(mode):
    if mode == "battery":                 # 电池模式不采样
        return
    try:
        append_file_safe(HISTORY, json.dumps({
            "ts": round(time.time(), 1), "temp": round(state["temp"], 1),
            "rpm": state["act"] if state["act"] > 0 else None,
            "w": round(state["power"], 1),
            "mode": mode, "pf": state["profile"]}) + "\n")
        state["hist_n"] += 1
        if state["hist_n"] >= 400:
            state["hist_n"] = 0
            with open(HISTORY) as f:
                lines = f.readlines()
            if len(lines) > HIST_TRIM_AT:
                write_file_safe(HISTORY, "".join(lines[-HIST_KEEP:]))
    except OSError:
        pass


def read_command():
    """消费命令文件。目录权限限定为 root:admin 0770；动词仍走严格白名单。
    合法: pause | resume | max | set <rpm> | profile <name> | target <c> | resetmodel
          | lowrange on|off | appquit | applaunch"""
    try:
        with open(CMD) as f:
            verb = f.read(64).strip()
        os.unlink(CMD)
    except OSError:
        return None
    if verb in ("pause", "resume", "max", "resetmodel", "appquit", "applaunch",
                "lowrange on", "lowrange off"):
        return verb
    if verb.startswith("profile ") and verb.split()[1] in PROFILES:
        return verb
    if re.fullmatch(r"set \d{1,5}", verb) or re.fullmatch(r"target \d{2}", verb):
        return verb
    return None


# ---------------------------------------------------------------- 控制

def set_override(kind, paused_by=None):
    """切换 None/pause/custom，并把"是否暂停"落盘（重启后仍然有效）。"""
    changed = (state["override"] == "pause") != (kind == "pause") or \
              (kind == "pause" and state["paused_by"] != paused_by)
    state["override"] = kind
    state["paused_by"] = paused_by if kind == "pause" else None
    if changed:
        state["model_dirty"] = True
        save_model(force=True)


def handle_command():
    verb = read_command()
    if verb is None:
        return
    if verb == "pause":
        set_override("pause", "user")
        set_auto("(paused by user)")
        log("paused by user — fans stay with the system until resumed")
    elif verb == "appquit":
        # 菜单栏应用退出：用户的直觉是"关掉了就别再管我的风扇"。已是用户手动暂停的保持原样。
        if state["override"] != "pause":
            set_override("pause", "quit")
            set_auto("(menu bar app quit)")
            log("menu bar app quit — fans handed back to the system")
    elif verb == "applaunch":
        if state["override"] == "pause" and state["paused_by"] == "quit":
            set_override(None)
            log("menu bar app launched — smart control resumed")
    elif verb == "resume":
        set_override(None)
        log("override cleared, smart control resumed")
    elif verb.startswith("lowrange "):
        state["low_range"] = verb.endswith(" on")
        state["in_low"] = False
        state["model_dirty"] = True
        save_model(force=True)
        log("extended low range -> %s" % ("on" if state["low_range"] else "off"))
    elif verb == "resetmodel":
        state["gains"] = {}
        state["ffmap"] = {}
        state["integ"] = 0.0
        state["model_dirty"] = True
        save_model(force=True)
        log("learned model reset")
    elif verb.startswith("profile "):
        state["profile"] = verb.split()[1]
        set_override(None)               # 选性格即进入智能调速
        state.update(integ=0.0, trend=0.0, last_temp=None, temps=[], cool=0)
        state["model_dirty"] = True
        save_model(force=True)
        log("profile -> %s (smart control active)" % state["profile"])
    elif verb.startswith("target "):
        t = float(verb.split()[1])
        if 40.0 <= t <= 80.0:
            PROFILES[state["profile"]]["target"] = t
            state["integ"] = 0.0
            log("target -> %.0f°C (profile %s)" % (t, state["profile"]))
    else:                                # max / set <rpm> → 手动定速
        rpm = state["fan_max"] if verb == "max" else float(verb.split()[1])
        lo = 0.0 if state["low_range"] else state["fan_min"]
        rpm = max(lo, min(state["fan_max"], rpm))
        if state["low_range"] and 0 < rpm < spin_floor():      # 死区吸附
            rpm = 0.0 if rpm < spin_floor() * 0.6 else spin_floor()
        set_override("custom")
        state["custom_rpm"] = rpm
        state["rpm"] = rpm
        # 手动定速期间控制器状态清零，避免切回智能档时残留积分瞬间顶满
        state.update(integ=0.0, trend=0.0, last_temp=None, temps=[], cool=0)
        ok = write_rpm(rpm)
        log("override: manual %d rpm%s" % (rpm, "" if ok else " (write pending — system holds control)"))


def release_stray(mode_hw):
    """我们没在控制、硬件却停在手动档（上一次交还失败 / 写到一半出错）：没人在看
    温度的手动档是最危险的状态，定期再交还一次。每分钟最多一次，不与别的工具高频互抢。"""
    if mode_hw == 1 and not state["manual"] and state["ticks"] % MODE_REASSERT == 0:
        set_auto("(idle but hardware is in manual mode — releasing)")


def control_tick(temp):
    state["ticks"] += 1
    state["temp"] = temp
    now_ts = time.time()
    last = state.get("last_tick")
    gap = now_ts - last if last else 0.0
    state["last_tick"] = now_ts

    # 命令永远第一时间消费。旧版把它放在"退避/唤醒"判断之后，系统持有风扇的那几分钟
    # 里界面点什么都没反应（最长 3 分钟），表现为"软件变得很慢/失灵"。
    handle_command()

    watts = read_power_watts()
    state["power"] = watts or 0.0
    act, mode_hw = read_smc_status()
    state["act"] = int(act) if act else 0
    state["act_known"] = act is not None     # 读到了 0 = 风扇真的停着，要如实上报而不是"无数据"
    state["mode_hw"] = mode_hw

    if state["override"] == "pause":
        # 暂停=风扇必须真的在系统手里。交还失败或被别的工具改回手动档，都要再交还一次。
        if mode_hw == 1 and (state["manual"] or state["ticks"] % MODE_REASSERT == 0):
            set_auto("(paused — hardware still in manual mode, releasing again)")
        state["manual"] = False
        state["err"] = None
        write_status("paused")
        return

    if gap > WAKE_GAP:                       # 睡眠唤醒：不与系统抢，先礼让
        log("wake detected (gap %.0fs) — yielding fan control for %.0fs" % (gap, WAKE_GRACE))
        # "礼让"必须是真的交还：解锁标志若还留着，系统热管理在礼让期里并没有拿回风扇
        if mode_hw == 1:
            set_auto("(wake)")
        lost_control()
        state.update(smc_until=now_ts + WAKE_GRACE, smc_fails=0, smc_first_fail=None, err=None)
        write_status("waking")
        return

    # 每拍对账：我们以为在手动控制、硬件却已不是手动档 = 被系统收回。立刻认账并重新
    # 接管（旧版每 60 秒才查一次，且查到后还要再等退避）。
    if state["manual"] and mode_hw is not None and mode_hw != 1:
        state["reclaims"] += 1
        if state["reclaims"] <= 3 or state["reclaims"] % 20 == 0:
            log("system reclaimed fan control (%s=%d, #%d) — re-engaging"
                % (state["fan_mode_key"], mode_hw, state["reclaims"]))
        lost_control()
        # 防敲打：一分钟内被收回 4 次以上，说明解锁也留不住控制权（未适配的固件/别的
        # 风扇工具在抢）。歇 30 秒再试，别每 3 秒写一轮模式键。
        recent = [t for t in state.get("reclaim_ts", []) if now_ts - t < 60.0] + [now_ts]
        state["reclaim_ts"] = recent
        if len(recent) >= RECLAIM_BURST:
            state["smc_until"] = now_ts + RECLAIM_COOLDOWN
            state["err"] = "fan_control_yield"
            state["reclaim_ts"] = []
            log("fan control keeps being reclaimed (%d times/min) — cooling off %.0fs"
                % (len(recent), RECLAIM_COOLDOWN))

    if not smc_ok():                     # 退避期：不写 SMC，但温度监控照常
        release_stray(mode_hw)
        write_status("degraded")
        return

    if state["override"] == "custom":
        if (not state["manual"] or abs(state["written"] - state["custom_rpm"]) >= 1
                or state["ticks"] % MODE_REASSERT == 0):
            write_rpm(state["custom_rpm"])   # 重申：抵抗睡眠唤醒/系统收回
        if state["manual"]:
            state["rpm"] = state["custom_rpm"]
        write_status("custom" if state["manual"] else "degraded")
        return

    fan_min, fan_max = state["fan_min"], state["fan_max"]
    p = prof()

    if not state["manual"]:
        # 开启低转区时必须始终接管：系统调度的下限就是标称最低转速（本机 2317），
        # 交还系统等于放弃低转/停转能力——而低转区的价值恰恰全在低温时段。
        if temp >= p["target"] - 2.0 or state["low_range"]:
            cur = act or fan_min
            start = max(cur, 0.0 if state["low_range"] else fan_min)
            state.update(integ=0.0, cool=0, trend=0.0, last_temp=temp)
            if write_rpm(start):             # 只有真的写成功才算接管、才记日志
                state["rpm"] = start
                log("temp=%.1f engage from %d rpm" % (temp, start))
        else:
            release_stray(mode_hw)
        write_status("manual" if state["manual"] else
                     "degraded" if state["err"] else "auto")
        return

    err = temp - p["target"]
    state["integ"] = max(-1500.0, min(fan_max - fan_min, state["integ"] + p["ki"] * err))

    # 趋势阻尼：只对"温度正在上升"发力，升势止住即退出
    d = temp - (state["last_temp"] if state["last_temp"] is not None else temp)
    state["last_temp"] = temp
    state["trend"] = state["trend"] * 0.5 + d * 0.5
    damp = p["kd"] * max(0.0, state["trend"])

    # 功耗突增预压制 + 前馈区间均值（发热量按时间积分口径）
    w = watts or 0.0
    if state["w_slow"] <= 0:
        state["w_slow"] = w
    if state["w_ff"] <= 0:
        state["w_ff"] = w
    dw = w - state["w_slow"]
    spike = min(1000.0, max(0.0, dw - 3.0) * p["spike"]) if dw > 3.0 else 0.0
    state["w_slow"] = state["w_slow"] * 0.90 + w * 0.10
    state["w_ff"] = state["w_ff"] * 0.85 + w * 0.15

    # 热模型辨识：dT/dt 用最近 5 个采样点的最小二乘斜率（无相位滞后，抗传感器噪声）
    now = time.time()
    hist = state.setdefault("dtq", [])
    hist.append((now, temp))
    del hist[:-5]
    if w > 8 and state["act"] > 0 and len(hist) == 5:
        t0 = hist[0][0]
        xs = [p[0] - t0 for p in hist]
        ys = [p[1] for p in hist]
        mx = sum(xs) / 5.0
        my = sum(ys) / 5.0
        den = sum((x - mx) ** 2 for x in xs)
        dtemp_dt = (sum((xs[i] - mx) * (ys[i] - my) for i in range(5)) / den) if den > 1e-6 else 0.0
        tm_add(temp, state["act"], w, dtemp_dt)
        if state["tm"]["since_fit"] >= TM_REFIT_EVERY:
            state["tm"]["since_fit"] = 0
            tm_fit()
            state["model_dirty"] = True

    # 前馈需求调制：整机功耗里有相当部分（屏幕/外设/充电损耗）并不进散热片，
    # 纯按瓦数拉转速会系统性过冲。温度距目标越远、且没有上升趋势，前馈越收敛；
    # 逼近目标或正在爬升时才完全放开——"压得住就不必吼"。
    margin = p["ff_margin"]
    demand = (temp - (p["target"] - margin)) / margin
    if state["trend"] > 0.05:                 # 正在明显爬升：提前放开，保留预判能力
        demand += min(0.5, state["trend"] * 4.0)
    demand = max(0.0, min(1.0, demand))
    state["ff_demand"] = demand
    # 低转区判定：温度有足够富余、没有上升趋势、功耗不高时，才把下限放到 0。
    # 迟滞：进入要 target−8，退出只要 target−4，避免在阈值附近反复停转/起转。
    floor = fan_min
    if state["low_range"]:
        margin = LOW_MARGIN_OFF if state["in_low"] else LOW_MARGIN_ON
        # 趋势门槛同样带迟滞：停转后温度自然回升是必然结果，若用进入时的严格门槛
        # 去判定"是否继续停转"，会立刻被自己造成的回温踢出低转区，形成停/转振荡。
        trend_gate = 0.15 if state["in_low"] else 0.02
        if (temp < p["target"] - margin and state["trend"] <= trend_gate
                and (watts or 0.0) < LOW_POWER_MAX):
            floor = 0.0
            state["in_low"] = True
        else:
            state["in_low"] = False
    else:
        state["in_low"] = False

    # 前馈基线随下限一起下移，否则 PI 需要攒出 2000+ 转的负差才够得着低转区
    ff_full = fan_min + ff_delta(state["w_ff"]) * p["ff_scale"]
    ff = floor + (ff_full - fan_min) * demand
    ff = min(ff, fan_max - FF_HEADROOM)   # 结构性保险：前馈永不吃满，PI 始终有下调权威

    # 稳态自学习：把积分携带的常差迁进平衡转速映射的相邻锚点（精确回代，指令连续）。
    # 注：前馈加了 HEADROOM 上限后，高功耗段转速不再钉满转，"未饱和"门禁得以满足，
    # 高功率锚点从此真正可学——旧版正因满转饱和，高功耗段的增益从未被修正过。
    state["temps"] = (state["temps"] + [temp])[-8:]
    if (len(state["temps"]) == 8 and max(state["temps"]) - min(state["temps"]) < 0.8
            and fan_min + 60 < state["rpm"] < fan_max - 60 and state["w_ff"] > 10
            and demand > 0.8):
        corr = LEARN_RATE * state["integ"]
        if abs(corr) > 0.5:
            ff_learn(state["w_ff"], corr)
            state["integ"] -= corr
            state["model_dirty"] = True
    save_model()

    cmd_raw = ff + spike + damp + p["kp"] * err + state["integ"]

    # 抗饱和反算：输出钳位与斜率限幅都是饱和环节，两者都要泄积分
    ceil = fan_min + (fan_max - fan_min) * p["cap_frac"]
    if cmd_raw > ceil:
        state["integ"] -= 0.06 * (cmd_raw - ceil)
    elif cmd_raw < floor:
        state["integ"] += 0.06 * (floor - cmd_raw)
    cmd = max(floor, min(ceil, cmd_raw))

    rate_up = p["up"][2] if err > 15 else p["up"][1] if err > 5 else p["up"][0]
    # 降速斜率随"温度低于目标的富余量"放宽：温度已经压得很低还维持高转速纯属噪音，
    # 但仍保持缓坡（最多 2.5 倍），不出现突然的转速跳水。
    slack = max(0.0, (p["target"] - temp - 3.0) / 5.0)
    rate_down = p["down"] * (1.0 + min(1.5, slack))
    raw_delta = cmd - state["rpm"]
    delta = max(-rate_down, min(rate_up, raw_delta))
    if raw_delta != delta:
        state["integ"] -= 0.06 * (raw_delta - delta)
    state["rpm"] += delta

    # 死区处理：0 与起转门限之间风扇无法稳定运行。停转与起转本身就是阶跃，
    # 对其做斜率限制没有物理意义（且会让转速卡在死区中段被反复弹回），因此直接跳变。
    sf = spin_floor()
    if floor <= 0 and cmd <= sf * 0.6:
        state["rpm"] = 0.0              # 指令要求停转 → 立即停（斜率限制对停转无意义）
    elif 0 < state["rpm"] < sf:
        # 死区不可驻留：无论指令从哪一侧带进来，风扇都跑不了这个转速，
        # 一律抬到可维持的最低转速（起转本身也是阶跃）。
        state["rpm"] = sf

    # 交还系统：温度足够低、且已降到最低档（避免高转速时误判交还造成温度反弹）。
    # 低转区内不交还——此时保持低转/停转正是用户要的效果，交还只会被系统拉回标称最低转速。
    if (not state["in_low"] and not state["low_range"]
            and temp < p["target"] - 9.0 and state["rpm"] <= fan_min + 100):
        state["cool"] += 1
        if state["cool"] >= RELEASE_HOLD:
            set_auto("(temp=%.1f stable)" % temp)
            write_status("auto")
            return
    else:
        state["cool"] = 0

    if abs(state["rpm"] - state["written"]) >= WRITE_BAND:
        target_rpm = state["rpm"]
        if write_rpm(target_rpm):
            log("temp=%.1f w=%.0f ff=%d(d%.2f) integ=%+d rpm=%d" %
                (temp, state["w_ff"], ff, demand, state["integ"], target_rpm))
    write_status("manual" if state["manual"] else "degraded")


# ---------------------------------------------------------------- 生命周期

def start_macmon():
    global macmon_proc, macmon_buf
    macmon_buf = b""
    macmon_proc = subprocess.Popen([MACMON, "pipe", "-i", "3000"],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   bufsize=0)


def stop_macmon():
    global macmon_proc, macmon_buf
    if macmon_proc:
        macmon_proc.kill()
        try:
            macmon_proc.wait(timeout=2)          # 回收，免得留僵尸进程
        except Exception:
            pass
        macmon_proc = None
    macmon_buf = b""


def read_macmon_line(timeout=MACMON_READ_TIMEOUT):
    """读一行采样。返回 str（一行）/ ""（进程已结束）/ None（超时，采样器卡住了）。
    旧版用阻塞的 readline()：macmon 一旦卡住不出数据，主循环永久挂起，风扇定格在
    最后写入的转速，没有任何兜底。"""
    global macmon_buf
    fd = macmon_proc.stdout.fileno()
    deadline = time.time() + timeout
    while b"\n" not in macmon_buf:
        left = deadline - time.time()
        if left <= 0:
            return None
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return None
        chunk = os.read(fd, 65536)
        if not chunk:
            return ""
        macmon_buf += chunk
    line, macmon_buf = macmon_buf.split(b"\n", 1)
    return line.decode("utf-8", "replace") + "\n"


def sensor_watchdog():
    """温度数据断流时把风扇还给系统。返回 True 表示已触发。"""
    last = state.get("last_tick")
    if not state["manual"] or not last or time.time() - last < SENSOR_TIMEOUT:
        return False
    set_auto("(no temperature data for %.0fs)" % (time.time() - last))
    state["err"] = "sensor_lost"
    state["act"] = 0
    write_status("degraded")
    return True


def battery_idle():
    """电池供电：不采样、不控扇，风扇交给系统（省电，也避免与系统的节能策略打架）。"""
    stop_macmon()
    if state["manual"]:
        set_auto("(on battery)")
    # 旧版在这里无条件 override=None：用户点了"交还系统"，拔一次电源再插回，
    # 它就自己重新接管了。暂停/手动定速都保留，插电后照旧生效。
    handle_command()             # 电池期间也消费命令，避免插电瞬间批量生效
    state["err"] = None          # 电池期间本来就不控，别挂着"系统暂时接管"的旧报错
    state["last_tick"] = None    # 否则插回电源的第一拍会被误判成"睡眠唤醒"
    state["act"] = 0
    write_status("battery")


def bail(signum, frame):
    stop_macmon()
    save_model(force=True)
    set_auto("(signal %d)" % signum)
    log("fanctld stopped by signal %d" % signum)
    sys.exit(0)


def ensure_cmd_channel():
    """命令通道目录必须是 root:admin 0770，否则菜单栏应用/命令行的指令一条也送不进来。
    实例（2026-12 本机）：目录属组是 wheel——迁移/旧版本留下的，而 BSD 的
    `install -d` 对已存在的目录不改属主属组——结果界面上"交还系统""切换性格"全部
    静默失效，用户以为"关掉了它还在控制"。启动时强制纠正，不依赖安装脚本。"""
    try:
        try:
            st = os.lstat(CMDDIR)
        except FileNotFoundError:
            os.mkdir(CMDDIR, 0o770)
            st = os.lstat(CMDDIR)
        if not stat.S_ISDIR(st.st_mode):         # 符号链接/普通文件：有人做了手脚，不碰
            log("WARN command channel %s is not a directory — commands disabled" % CMDDIR)
            return False
        gid = grp.getgrnam("admin").gr_gid
        if st.st_uid != 0 or st.st_gid != gid or stat.S_IMODE(st.st_mode) != 0o770:
            os.chown(CMDDIR, 0, gid, follow_symlinks=False)
            os.chmod(CMDDIR, 0o770)
            log("command channel permissions repaired (was uid=%d gid=%d mode=%o)"
                % (st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode)))
        return True
    except (OSError, KeyError) as e:
        log("WARN cannot prepare command channel: %r" % e)
        return False


def preflight():
    """启动自检：可执行体归属校验 + 风扇探测 + 硬件状态对账。"""
    ensure_cmd_channel()
    for path in (SMCFAN, MACMON):
        problem = verify_executable(path)
        if problem:
            log("FATAL preflight: %s" % problem)
            state["err"] = problem
            write_status("error")
            return False
    if not probe_fans():
        r = smcfan("probe")
        if r and "fans=" in (r.stdout or "") and "actual=0" in r.stdout:
            log("SMC appears wedged at startup — waiting 45s for it to recover")
            time.sleep(45)
            probe_fans()
    if state["fans"] <= 0:
        log("FATAL: no controllable fans on this machine")
        state["err"] = "no controllable fans"
        write_status("error")
        return False
    # 对账：无论上个实例留下什么状态，先把硬件交还系统，从干净起点开始
    smcfan("auto")
    state.update(manual=False, rpm=0.0, written=0.0)
    log("preflight ok: fans=%d range=%d~%d rpm" %
        (state["fans"], state["fan_min"], state["fan_max"]))
    return True


def main():
    signal.signal(signal.SIGTERM, bail)
    signal.signal(signal.SIGINT, bail)
    state["machine"] = machine_id()
    state["tm"] = tm_init()
    load_model()
    if not preflight():
        time.sleep(60)                   # 让 launchd 的 KeepAlive 慢速重试而非狂刷
        sys.exit(1)
    log("fanctld started (profile=%s target=%.0f)" % (state["profile"], prof()["target"]))
    try:
        while True:
            if not on_ac_power():
                battery_idle()
                time.sleep(BATT_POLL)
                continue
            if macmon_proc is None or macmon_proc.poll() is not None:
                start_macmon()
            line = read_macmon_line()
            if not line:                         # 进程结束("")或卡住(None)：重启采样器
                if line is None:
                    log("temperature sampler stalled — restarting it")
                stop_macmon()
                sensor_watchdog()
                time.sleep(3)
                continue
            try:
                temp = json.loads(line)["temp"]["cpu_temp_avg"]
            except (ValueError, KeyError, TypeError):
                sensor_watchdog()
                continue
            if not (temp and temp > 1):
                sensor_watchdog()                # 采样器在跑但读数无效：同样算断流
            else:
                try:
                    control_tick(temp)
                    state["tick_errors"] = 0
                except Exception as e:          # 单拍异常不应导致风扇失控
                    state["tick_errors"] = state.get("tick_errors", 0) + 1
                    log("control_tick error (%d): %r" % (state["tick_errors"], e))
                    if state["tick_errors"] >= 20:
                        log("too many consecutive errors — exiting for launchd restart")
                        raise
    finally:
        stop_macmon()
        save_model(force=True)
        set_auto("(daemon exit)")
        log("fanctld stopped")


if __name__ == "__main__":
    main()
