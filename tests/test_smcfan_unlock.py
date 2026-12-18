"""smcfan 的解锁/接管/交还逻辑：用 mock_smc.h 模拟各代机型的 SMC，离线验证写入顺序。
不需要 root，不碰真实硬件。"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class SmcfanUnlockTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.bin = os.path.join(cls.tmp.name, "smcfan-mock")
        subprocess.run(["clang", "-O2", "-DSMCFAN_MOCK", "-framework", "IOKit",
                        "-o", cls.bin, str(ROOT / "smc" / "smcfan.c")], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def machine(self, model, **extra):
        """建一台模拟机：2 个风扇，初始都在系统手里。"""
        md = "md" if model == 5 else "Md"
        locked = model in (3, 4)
        keys = {"!mdl": model, "FNum": 2}
        if model == 2:
            keys["Ftst"] = 0
        for i in (0, 1):
            keys.update({"F%dAc" % i: 0, "F%dTg" % i: 0, "F%dMn" % i: 1350,
                         "F%dMx" % i: 5349, "F%d%s" % (i, md): 3 if locked else 0})
        if locked:
            keys["Ftst"] = 0
        keys.update(extra)
        self.state = os.path.join(self.tmp.name, "state-%s" % self.id().split(".")[-1])
        with open(self.state, "w") as f:
            for k, v in keys.items():
                f.write("%s %g\n" % (k, v))
        self.md = md

    def run_tool(self, *args):
        return subprocess.run([self.bin, *args], capture_output=True, text=True,
                              env={"SMCFAN_MOCK_STATE": self.state}, timeout=30)

    def keys(self):
        out = {}
        with open(self.state) as f:
            for line in f:
                k, v = line.split()
                out[k] = float(v)
        return out

    # ---- 无 Ftst 键的机型：直接写即可，不得去碰不存在的键 ---------------------------
    def test_m1_engages_without_unlock(self):
        self.machine(1)
        r = self.run_tool("set", "3000")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("unlock=ftst", r.stdout)
        k = self.keys()
        self.assertEqual((k["F0Md"], k["F1Md"], k["F0Tg"], k["F1Tg"]), (1, 1, 3000, 3000))
        self.assertNotIn("Ftst", k)

    # ---- M1/M2：有 Ftst 键、热管理不强制——解锁标志照常置位并在交还时清掉 ----
    def test_m1_with_ftst_key_sets_and_clears_flag(self):
        self.machine(2)
        self.assertEqual(self.run_tool("set", "3000").returncode, 0)
        k = self.keys()
        self.assertEqual((k["Ftst"], k["F0Md"], k["F0Tg"]), (1, 1, 3000))
        self.assertEqual(self.run_tool("auto").returncode, 0)
        k = self.keys()
        self.assertEqual((k["Ftst"], k["F0Md"]), (0, 0))

    # ---- M5：小写模式键、无 Ftst ---------------------------------------------
    def test_m5_lowercase_mode_key(self):
        self.machine(5)
        r = self.run_tool("set", "2500")
        self.assertEqual(r.returncode, 0, r.stderr)
        k = self.keys()
        self.assertEqual((k["F0md"], k["F1md"], k["F0Tg"]), (1, 1, 2500))
        self.assertEqual(self.run_tool("auto").returncode, 0)
        self.assertEqual(self.keys()["F0md"], 0)

    # ---- M3/M4 严格：不解锁写不进去；解锁后要等热管理让出 --------------------
    def test_m3_strict_unlocks_then_engages(self):
        self.machine(3, **{"!grc": 3})          # 热管理拖 3 次才让出
        r = self.run_tool("set", "4000")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("unlock=ftst", r.stdout)
        k = self.keys()
        self.assertEqual((k["Ftst"], k["F0Md"], k["F1Md"], k["F0Tg"], k["F1Tg"]),
                         (1, 1, 1, 4000, 4000))

    def test_m3_second_write_does_not_reunlock(self):
        self.machine(3)
        self.assertEqual(self.run_tool("set", "4000").returncode, 0)
        r = self.run_tool("set", "4200")        # 已在手动档：只写目标转速，不再碰模式键/Ftst
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("unlock=ftst", r.stdout)
        self.assertEqual(self.keys()["F0Tg"], 4200)

    def test_m3_lazy_plain_write_would_be_reclaimed(self):
        """对照组：证明模拟的"宽松"机型在不解锁时确实会收回——即 2.7.x 的故障形态。"""
        self.machine(4)
        with open(self.state) as f:
            txt = f.read().replace("F0Md 3", "F0Md 1").replace("F1Md 3", "F1Md 1")
        with open(self.state, "w") as f:
            f.write(txt)                         # 模拟旧版：Ftst=0 时直接把模式写成 1
        r = self.run_tool("status")
        self.assertIn("mode=3", r.stdout, "未解锁的手动档应在下一次访问前被热管理收回")

    # ---- M3/M4 宽松（本机实测形态）：不解锁也能写成功，但会被收回 ------------
    def test_m3_lazy_reclaim_is_recovered_with_unlock(self):
        self.machine(4)
        self.assertEqual(self.run_tool("set", "4000").returncode, 0)
        k = self.keys()
        self.assertEqual(k["Ftst"], 1, "接管前模式是 3（系统持有）→ 必须走解锁路径")
        # 之后热管理不应再收回：再读一次状态仍是手动
        r = self.run_tool("status")
        self.assertIn("mode=1", r.stdout)
        self.assertIn("ftst=1", r.stdout)
        self.assertIn("actual=4000", r.stdout)

    # ---- 交还：先还模式，再清 Ftst；清完后系统重新持有 -----------------------
    def test_auto_restores_modes_then_clears_ftst(self):
        self.machine(3)
        self.assertEqual(self.run_tool("set", "4000").returncode, 0)
        r = self.run_tool("auto")
        self.assertEqual(r.returncode, 0, r.stderr)
        k = self.keys()
        self.assertEqual(k["Ftst"], 0, "解锁标志必须清掉，否则系统热管理一直被旁路")
        self.assertNotEqual(k["F0Md"], 1)
        self.assertNotEqual(k["F1Md"], 1)
        self.assertLess(r.stdout.index("fan1 -> auto"), r.stdout.index("Ftst -> 0"))

    def test_auto_clears_stale_ftst_even_if_modes_already_system(self):
        self.machine(3, Ftst=1)                 # 上个实例崩溃留下的残留标志
        r = self.run_tool("auto")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.keys()["Ftst"], 0)

    def test_auto_is_idempotent(self):
        self.machine(3)
        self.assertEqual(self.run_tool("auto").returncode, 0)
        self.assertEqual(self.run_tool("auto").returncode, 0)

    # ---- 解锁无效的固件：必须认输（退出码 3）且不留残局 ----------------------
    def test_unlock_refused_returns_3_and_cleans_up(self):
        self.machine(3, **{"!own": 1})
        r = self.run_tool("set", "4000")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        k = self.keys()
        self.assertEqual(k["Ftst"], 0, "没拿到控制权就不能把解锁标志留在那里")
        self.assertNotEqual(k["F0Md"], 1)
        self.assertEqual(k["F0Tg"], 0)

    def test_target_clamped_to_hardware_max_and_nonnegative(self):
        self.machine(1)
        self.run_tool("set", "99999")
        self.assertEqual(self.keys()["F0Tg"], 5349)
        self.run_tool("set", "-5")
        self.assertEqual(self.keys()["F0Tg"], 0)

    def test_status_reports_mode_numbers(self):
        self.machine(3)
        r = self.run_tool("status")
        self.assertEqual(r.returncode, 0)
        self.assertIn("fans=2 ftst=0", r.stdout)
        self.assertIn("fan0 actual=0 target=0 mode=3", r.stdout)


if __name__ == "__main__":
    unittest.main()
