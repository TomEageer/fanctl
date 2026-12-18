"""控制权与"关掉就别再管"相关的离线回归测试（2.8.0）。

用一台模拟的 M3 机器跑守护进程的真实控制逻辑：热管理会把没解锁的手动档收回、
也可以被配置成怎么解锁都不让出。覆盖 2.7.x 在真机上暴露的全部故障形态：
  * 被系统收回后还以为自己在控温（状态说谎、积分累加、几分钟不重新接管）
  * 暂停（交还系统）拔一次电源就失效 / 重启服务就失效
  * 系统持有风扇期间界面指令无响应
  * 命令通道目录权限不对，指令一条都送不进来
不需要 root，不碰真实硬件。
"""
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Hardware:
    """模拟 SMC 风扇 + macOS 热管理（thermalmonitord）。"""

    def __init__(self):
        self.mode = 3            # 0 自动 / 1 手动 / 3 系统热管理持有
        self.ftst = 0
        self.tg = 0.0
        self.act = 0.0
        self.refuse_unlock = False   # True：怎么解锁都不让出（set 返回 3）
        self.stubborn = False        # True：即便解锁了，每拍照样收回
        self.sets = 0
        self.autos = 0

    def thermal_manager(self):
        """每个控制拍之间跑一次：没解锁的手动档会被收回，风扇停转。"""
        if self.mode == 1 and (self.ftst == 0 or self.stubborn):
            self.mode, self.tg, self.act = 3, 0.0, 0.0

    def smcfan(self, *args):
        out, code = "", 0
        if args == ("probe",):
            out = ("fans=2\n"
                   "fan0 actual=%.0f target=%.0f min=1350 max=5349 mode=auto mode_key=F0Md\n"
                   "fan1 actual=%.0f target=%.0f min=1458 max=5777 mode=auto mode_key=F1Md\n"
                   % (self.act, self.tg, self.act, self.tg))
        elif args == ("status",):
            out = ("fans=2 ftst=%d\nfan0 actual=%.0f target=%.0f mode=%d\n"
                   "fan1 actual=%.0f target=%.0f mode=%d\n"
                   % (self.ftst, self.act, self.tg, self.mode, self.act, self.tg, self.mode))
        elif args[0] == "get":
            vals = {"F0Md": self.mode, "F0Ac": self.act, "F0Tg": self.tg, "Ftst": self.ftst}
            if args[1] in vals:
                out = "%s type=x size=1 value=%.1f\n" % (args[1], vals[args[1]])
            else:
                code = 1
        elif args[0] == "set":
            self.sets += 1
            if self.refuse_unlock:
                code = 3
            else:
                if self.ftst == 0:
                    out = "unlock=ftst wait_ms=500\n"
                self.ftst, self.mode = 1, 1
                self.tg = self.act = float(args[1])
        elif args == ("auto",):
            self.autos += 1
            self.mode, self.ftst, self.tg, self.act = 3, 0, 0.0, 0.0
        else:
            raise AssertionError("unexpected smcfan call: %r" % (args,))
        return subprocess.CompletedProcess(args, code, stdout=out, stderr="")


class Rig:
    """一个守护进程实例 + 一台模拟机 + 一个临时运行目录。"""

    def __init__(self, rundir, hw=None, clock=None):
        spec = importlib.util.spec_from_file_location("fanctld_rig", ROOT / "daemon" / "fanctld.py")
        f = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(f)
        self.f, self.hw = f, hw or Hardware()
        self.clock = clock or [1_000_000.0]
        self.logs = []
        f.RUNDIR = rundir
        f.STATUS = rundir + "/status.json"
        f.HISTORY = rundir + "/history.jsonl"
        f.MODEL = rundir + "/model.json"
        f.CMDDIR = rundir + "/cmd"
        f.CMD = f.CMDDIR + "/cmd"
        os.makedirs(f.CMDDIR, exist_ok=True)
        f.smcfan = self.hw.smcfan
        f.log = self.logs.append
        f.read_power_watts = lambda: 30.0
        f.stop_macmon = lambda: None
        f.time = SimpleNamespace(time=lambda: self.clock[0], strftime=lambda *a: "T")
        f.state["machine"] = "Mac15,7"
        f.state["tm"] = f.tm_init()
        f.load_model()
        assert f.probe_fans()

    def tick(self, temp, n=1, dt=3.0):
        for _ in range(n):
            self.hw.thermal_manager()
            self.clock[0] += dt
            self.f.control_tick(temp)

    def send(self, verb):
        with open(self.f.CMD, "w") as fh:
            fh.write(verb)

    def status(self):
        with open(self.f.STATUS) as fh:
            return json.load(fh)

    def logged(self, needle):
        return [m for m in self.logs if needle in m]


class OwnershipTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.rig = Rig(self.tmp.name)

    # ------------------------------------------------------------ 接管与收回
    def test_engage_unlocks_and_holds_control(self):
        r = self.rig
        r.tick(60.0, n=200)                      # 10 分钟：旧版在这期间会被收回好几次
        self.assertEqual((r.hw.mode, r.hw.ftst), (1, 1))
        self.assertGreater(r.hw.act, 1350)
        self.assertEqual(r.status()["mode"], "manual")
        self.assertIsNone(r.status()["err"])
        self.assertEqual(r.f.state["reclaims"], 0)
        self.assertEqual(len(r.logged("unlocked via Ftst")), 1)

    def test_reclaim_is_noticed_and_recovered_within_one_tick(self):
        r = self.rig
        r.tick(60.0, n=20)
        self.assertTrue(r.f.state["manual"])
        r.hw.mode, r.hw.ftst, r.hw.tg, r.hw.act = 3, 0, 0.0, 0.0   # 系统强行收回，风扇停转
        r.tick(70.0)
        self.assertEqual(r.hw.mode, 1, "发现被收回的同一拍就应重新接管")
        self.assertGreater(r.hw.act, 0)
        self.assertEqual(r.status()["mode"], "manual")
        self.assertEqual(len(r.logged("system reclaimed fan control")), 1)

    def test_system_hold_is_reported_truthfully_without_windup(self):
        """2.7.x 实锤：系统持有风扇（实际 0 转、80°C），服务却报"智能调速 5349 转"。"""
        r = self.rig
        r.tick(60.0, n=20)
        r.hw.refuse_unlock = True
        r.hw.mode, r.hw.ftst, r.hw.tg, r.hw.act = 3, 0, 0.0, 0.0
        r.tick(80.0, n=100)                      # 5 分钟拿不回控制权
        st = r.status()
        self.assertEqual(st["mode"], "degraded")
        self.assertEqual(st["err"], "fan_control_yield")
        self.assertIsNone(st["rpm"], "没有控制权时不能上报指令转速")
        self.assertEqual(st["act"], 0, "风扇停转要如实报 0，而不是「无数据」")
        self.assertFalse(r.f.state["manual"])
        self.assertEqual(r.f.state["integ"], 0.0, "没有控制权时积分不得累加")
        self.assertEqual(r.hw.mode, 3)
        # 退避有上限：5 分钟内应反复重试，而不是越等越久
        self.assertLessEqual(r.f.state["smc_until"] - r.clock[0], r.f.SMC_BACKOFF_MAX)
        self.assertGreaterEqual(r.hw.sets, 5)
        # 一旦系统肯让出，下一个重试窗口内恢复
        r.hw.refuse_unlock = False
        r.tick(80.0, n=25)
        self.assertEqual(r.hw.mode, 1)
        self.assertEqual(r.status()["mode"], "manual")
        self.assertIsNone(r.status()["err"])

    def test_log_never_claims_a_write_that_failed(self):
        r = self.rig
        r.hw.refuse_unlock = True
        r.tick(80.0, n=60)
        self.assertEqual(r.logged("engage from"), [])
        self.assertEqual([m for m in r.logs if " ff=" in m], [])
        self.assertTrue(r.logged("system holds fan control"))

    def test_stubborn_reclaim_cools_off_instead_of_hammering(self):
        """解锁也留不住控制权时，不能每 3 秒写一轮模式键。"""
        r = self.rig
        r.hw.stubborn = True
        r.tick(70.0, n=100)                      # 5 分钟
        self.assertTrue(r.logged("keeps being reclaimed"))
        self.assertLess(r.hw.sets, 60, "100 拍里写入次数应明显少于拍数")
        self.assertIn(r.status()["mode"], ("degraded", "manual"))

    def test_half_finished_write_is_rolled_back(self):
        """模式已切到手动、转速却没写进去：不能把风扇留在没人管的手动档。"""
        r = self.rig
        real = r.hw.smcfan

        def flaky(*args):
            if args[0] == "set":
                r.hw.mode, r.hw.ftst = 1, 1          # 模式写进去了……
                return subprocess.CompletedProcess(args, 1, stdout="", stderr="write F0Tg failed")
            return real(*args)
        r.f.smcfan = flaky
        r.tick(70.0)
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0), "写入出错后应立即尽力交还")
        self.assertEqual(r.status()["mode"], "degraded")

    def test_stray_manual_mode_is_released_while_idle(self):
        r = self.rig
        r.tick(40.0)                             # 温度低：待命，不接管
        self.assertEqual(r.status()["mode"], "auto")
        r.hw.mode, r.hw.ftst, r.hw.tg, r.hw.act = 1, 1, 1350.0, 1350.0   # 残留的手动档
        r.tick(40.0, n=r.f.MODE_REASSERT + 1)
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0))

    def test_wake_hands_fans_back_for_real(self):
        r = self.rig
        r.tick(60.0, n=5)
        self.assertEqual((r.hw.mode, r.hw.ftst), (1, 1))
        r.clock[0] += 3600
        r.hw.stubborn = False
        r.f.control_tick(60.0)                   # 醒来第一拍（硬件还停在睡前的手动档）
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0), "礼让期内风扇必须真的在系统手里")

    def test_first_tick_after_battery_is_not_mistaken_for_wake(self):
        r = self.rig
        r.tick(60.0, n=5)
        r.f.battery_idle()
        r.clock[0] += 3600                       # 用了一小时电池
        r.tick(60.0)
        self.assertEqual(r.logged("wake detected"), [])
        self.assertEqual(r.status()["mode"], "manual")

    def test_real_wake_still_yields_first(self):
        r = self.rig
        r.tick(60.0, n=5)
        r.clock[0] += 3600                       # 睡了一小时（期间没有任何拍）
        r.tick(60.0)
        self.assertEqual(len(r.logged("wake detected")), 1)
        self.assertEqual(r.status()["mode"], "waking")
        r.tick(60.0, n=20)                       # 礼让期过后恢复
        self.assertEqual(r.status()["mode"], "manual")

    # ------------------------------------------------------------ 暂停（交还系统）
    def test_pause_releases_hardware_and_reports_paused(self):
        r = self.rig
        r.tick(60.0, n=10)
        r.send("pause")
        r.tick(80.0)
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0), "交还后解锁标志也必须清掉")
        st = r.status()
        self.assertEqual((st["mode"], st["pausedBy"]), ("paused", "user"))
        r.tick(90.0, n=100)                      # 再热也不许自作主张接管
        self.assertNotEqual(r.hw.mode, 1)
        self.assertEqual(r.status()["mode"], "paused")

    def test_pause_survives_unplug_and_replug(self):
        """2.7.x：电池分支里无条件 override=None，拔插一次电源暂停就没了。"""
        r = self.rig
        r.tick(60.0, n=10)
        r.send("pause")
        r.tick(60.0)
        for _ in range(5):
            r.f.battery_idle()
            r.clock[0] += 30
        self.assertEqual(r.status()["mode"], "battery")
        r.tick(85.0, n=30)                       # 插回电源，机器很热
        self.assertEqual(r.status()["mode"], "paused")
        self.assertNotEqual(r.hw.mode, 1)

    def test_pause_survives_daemon_restart(self):
        r = self.rig
        r.tick(60.0, n=10)
        r.send("pause")
        r.tick(60.0)
        fresh = Rig(self.tmp.name, hw=r.hw, clock=r.clock)   # 服务重启 / 电脑重启
        self.assertEqual(fresh.f.state["override"], "pause")
        fresh.tick(85.0, n=30)
        self.assertEqual(fresh.status()["mode"], "paused")
        self.assertNotEqual(r.hw.mode, 1)
        fresh.send("resume")
        fresh.tick(85.0, n=2)
        self.assertEqual(r.hw.mode, 1)
        again = Rig(self.tmp.name, hw=r.hw, clock=r.clock)
        self.assertIsNone(again.f.state["override"], "恢复之后重启不应又回到暂停")

    def test_pause_is_reasserted_if_hardware_is_still_manual(self):
        r = self.rig
        r.send("pause")
        r.tick(60.0)
        r.hw.mode, r.hw.ftst, r.hw.tg, r.hw.act = 1, 1, 1350.0, 1350.0   # 交还失败/被别的工具改回
        r.tick(60.0, n=r.f.MODE_REASSERT + 1)
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0))

    def test_commands_are_consumed_while_system_holds_control(self):
        """2.7.x：退避期直接 return，最长 3 分钟界面点什么都没反应。"""
        r = self.rig
        r.hw.refuse_unlock = True
        r.tick(80.0, n=10)
        self.assertGreater(r.f.state["smc_until"], r.clock[0], "此刻应处于退避期")
        r.send("pause")
        r.tick(80.0)
        self.assertFalse(os.path.exists(r.f.CMD), "命令应在下一拍就被取走")
        self.assertEqual(r.status()["mode"], "paused")
        self.assertIsNone(r.status()["err"])

    def test_commands_are_consumed_on_battery(self):
        r = self.rig
        r.send("profile cool")
        r.f.battery_idle()
        self.assertEqual(r.f.state["profile"], "cool")
        self.assertIsNone(r.status()["err"])

    # ------------------------------------------------------------ 应用退出 / 启动
    def test_app_quit_hands_fans_back_and_launch_resumes(self):
        r = self.rig
        r.tick(60.0, n=10)
        r.send("appquit")
        r.tick(60.0)
        st = r.status()
        self.assertEqual((st["mode"], st["pausedBy"]), ("paused", "quit"))
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0))
        fresh = Rig(self.tmp.name, hw=r.hw, clock=r.clock)   # 期间电脑重启也一样
        fresh.tick(85.0, n=10)
        self.assertEqual(fresh.status()["mode"], "paused")
        fresh.send("applaunch")
        fresh.tick(60.0, n=2)
        self.assertEqual(fresh.status()["mode"], "manual")
        self.assertEqual(r.hw.mode, 1)

    def test_app_launch_does_not_override_a_user_pause(self):
        r = self.rig
        r.send("pause")
        r.tick(60.0)
        r.send("appquit")                        # 用户已手动暂停：退出不改变归因
        r.tick(60.0)
        self.assertEqual(r.status()["pausedBy"], "user")
        r.send("applaunch")
        r.tick(80.0, n=5)
        self.assertEqual(r.status()["mode"], "paused")
        self.assertNotEqual(r.hw.mode, 1)

    def test_app_launch_is_a_noop_when_running_normally(self):
        r = self.rig
        r.tick(60.0, n=10)
        r.send("applaunch")
        r.tick(60.0)
        self.assertEqual(r.status()["mode"], "manual")

    # ------------------------------------------------------------ 手动定速
    def test_custom_speed_survives_battery_and_reclaim(self):
        r = self.rig
        r.send("set 3000")
        r.tick(60.0)
        self.assertEqual((r.hw.mode, r.hw.tg), (1, 3000.0))
        self.assertEqual((r.status()["mode"], r.status()["rpm"]), ("custom", 3000))
        r.f.battery_idle()
        self.assertEqual(r.hw.mode, 3)
        r.tick(60.0)                             # 插回电源
        self.assertEqual((r.hw.mode, r.hw.tg), (1, 3000.0))
        r.hw.mode, r.hw.ftst, r.hw.tg, r.hw.act = 3, 0, 0.0, 0.0   # 被系统收回
        r.tick(60.0)
        self.assertEqual((r.hw.mode, r.hw.tg), (1, 3000.0))
        self.assertEqual(r.status()["rpm"], 3000)

    def test_custom_speed_reports_degraded_when_system_refuses(self):
        r = self.rig
        r.hw.refuse_unlock = True
        r.send("max")
        r.tick(60.0, n=3)
        st = r.status()
        self.assertEqual(st["mode"], "degraded", "写不进去就不能报告「手动定速」")
        self.assertEqual(st["err"], "fan_control_yield")

    def test_custom_speed_is_not_restored_after_restart(self):
        r = self.rig
        r.send("set 1400")
        r.tick(60.0)
        fresh = Rig(self.tmp.name, hw=Hardware(), clock=r.clock)
        self.assertIsNone(fresh.f.state["override"])

    # ------------------------------------------------------------ 状态文件
    def test_status_carries_daemon_version(self):
        r = self.rig
        r.tick(60.0)
        self.assertEqual(r.status()["ver"], r.f.VERSION)
        self.assertIsNone(r.status()["pausedBy"])

    def test_battery_status_drops_stale_error(self):
        r = self.rig
        r.hw.refuse_unlock = True
        r.tick(80.0, n=5)
        self.assertEqual(r.status()["err"], "fan_control_yield")
        r.f.battery_idle()
        st = r.status()
        self.assertEqual((st["mode"], st["err"], st["temp"]), ("battery", None, None))


class WatchdogTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.rig = Rig(self.tmp.name)

    def test_fans_are_handed_back_when_temperature_data_stops(self):
        """解锁后系统热管理已让出：温度断流还不交还 = 风扇定格、没人看温度。"""
        r = self.rig
        r.tick(60.0, n=10)
        self.assertEqual((r.hw.mode, r.hw.ftst), (1, 1))
        r.clock[0] += r.f.SENSOR_TIMEOUT - 5
        self.assertFalse(r.f.sensor_watchdog(), "短暂抖动不应触发")
        self.assertEqual(r.hw.mode, 1)
        r.clock[0] += 10
        self.assertTrue(r.f.sensor_watchdog())
        self.assertEqual((r.hw.mode, r.hw.ftst), (3, 0))
        st = r.status()
        self.assertEqual((st["mode"], st["err"], st["rpm"]), ("degraded", "sensor_lost", None))

    def test_watchdog_is_idle_when_not_in_control(self):
        r = self.rig
        r.send("pause")
        r.tick(60.0)
        autos = r.hw.autos
        r.clock[0] += 3600
        self.assertFalse(r.f.sensor_watchdog())
        self.assertEqual(r.hw.autos, autos)

    def test_control_resumes_when_data_returns(self):
        r = self.rig
        r.tick(60.0, n=10)
        r.clock[0] += 40
        self.assertTrue(r.f.sensor_watchdog())
        r.clock[0] += 5                          # 数据恢复（间隔未达"睡眠唤醒"门槛）
        r.tick(60.0, n=2)
        self.assertEqual(r.hw.mode, 1)
        self.assertEqual(r.status()["mode"], "manual")
        self.assertIsNone(r.status()["err"])


class PlumbingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.rig = Rig(self.tmp.name)
        self.f = self.rig.f

    def test_command_channel_permissions_are_repaired(self):
        f = self.f
        os.chmod(f.CMDDIR, 0o755)                # 错误权限（真机上是属组 wheel）
        calls = []
        real_chmod = os.chmod
        f.os = SimpleNamespace(
            lstat=os.lstat, mkdir=os.mkdir,
            chown=lambda p, u, g, follow_symlinks=True: calls.append(("chown", p, u, g)),
            chmod=lambda p, m: (calls.append(("chmod", p, m)), real_chmod(p, m))[0],
            path=os.path, getsize=os.path.getsize)
        self.assertTrue(f.ensure_cmd_channel())
        admin = __import__("grp").getgrnam("admin").gr_gid
        self.assertIn(("chown", f.CMDDIR, 0, admin), calls)
        self.assertIn(("chmod", f.CMDDIR, 0o770), calls)
        self.assertEqual(stat.S_IMODE(os.lstat(f.CMDDIR).st_mode), 0o770)
        self.assertTrue(self.rig.logged("command channel permissions repaired"))

    def test_command_channel_is_created_if_missing(self):
        f = self.f
        os.rmdir(f.CMDDIR)
        f.os = SimpleNamespace(lstat=os.lstat, mkdir=os.mkdir, chmod=os.chmod,
                               chown=lambda *a, **k: None, path=os.path)
        self.assertTrue(f.ensure_cmd_channel())
        self.assertTrue(os.path.isdir(f.CMDDIR))

    def test_command_channel_symlink_is_refused(self):
        f = self.f
        os.rmdir(f.CMDDIR)
        os.symlink(self.tmp.name, f.CMDDIR)      # 有人把通道指到别处：不跟随、不改权限
        self.assertFalse(f.ensure_cmd_channel())

    def test_unknown_verbs_are_dropped(self):
        for verb in ("rm -rf /", "set 999999", "profile turbo", "pause; resume", ""):
            self.rig.send(verb)
            self.assertIsNone(self.f.read_command(), verb)
            self.assertFalse(os.path.exists(self.f.CMD))

    def test_ac_detection_and_power_share_one_ioreg_call(self):
        f = self.f
        spec = importlib.util.spec_from_file_location("fanctld_real", ROOT / "daemon" / "fanctld.py")
        g = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(g)               # 用未打桩的模块测真实解析
        calls = []
        text = {"v": '  "ExternalConnected" = Yes\n  "SystemPowerIn" = 42000\n'
                     '  "Amperage" = 0\n  "Voltage" = 12000\n'}

        def fake_run(cmd, **kw):
            calls.append(cmd[0])
            return subprocess.CompletedProcess(cmd, 0, stdout=text["v"], stderr="")
        g.subprocess = SimpleNamespace(run=fake_run)
        self.assertTrue(g.on_ac_power())
        self.assertAlmostEqual(g.read_power_watts(), 42.0)
        self.assertEqual(calls, [g.IOREG], "同一拍内只应调用一次 ioreg，且不再调用 pmset")
        text["v"] = '  "ExternalConnected" = No\n  "SystemPowerIn" = 0\n'
        self.assertFalse(g.on_ac_power())
        text["v"] = ""                           # 台式机没有电池：按插电处理
        self.assertTrue(g.on_ac_power())
        self.assertFalse(hasattr(g, "PMSET"))
        del f

    def test_log_rotation_keeps_previous_file(self):
        spec = importlib.util.spec_from_file_location("fanctld_log", ROOT / "daemon" / "fanctld.py")
        g = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(g)
        g.LOG = os.path.join(self.tmp.name, "fanctl.log")
        with open(g.LOG, "w") as fh:
            fh.write("x" * ((1 << 20) + 10))
        g.log("after rotation")
        self.assertGreater(os.path.getsize(g.LOG + ".1"), 1 << 20)
        with open(g.LOG) as fh:
            self.assertIn("after rotation", fh.read())


if __name__ == "__main__":
    unittest.main()
