/*
 * smcfan — Apple Silicon SMC 风扇读写工具（fanctl 项目核心）
 * 通过 AppleSMC IOKit 用户客户端读写风扇寄存器，与 Macs Fan Control/Stats 同通道。
 * 关键键位（M 系芯片）：
 *   FNum (ui8 ) 风扇数量
 *   F%dAc (flt) 实际转速     F%dTg (flt) 目标转速
 *   F%dMn (flt) 最低转速     F%dMx (flt) 最高转速
 *   F%dMd / F%dmd (ui8) 模式 0=系统自动 1=手动 3=系统热管理持有（M5 Max 使用小写 md）
 *   Ftst (ui8) 解锁标志：1=热管理让出风扇（M3/M4 接管前必须置 1），0=正常
 * 用法:
 *   smcfan probe            列出所有风扇状态
 *   smcfan status           每拍读数：实际/目标转速、模式、解锁标志（守护进程用）
 *   smcfan set <rpm>        全部风扇手动定速（必要时 Ftst 解锁 → 写 Md=1 + Tg）
 *   smcfan auto             全部风扇交还系统自动（写 Md=0，再清 Ftst）
 *   退出码: 0 成功 / 1 出错 / 2 用法 / 3 系统持有风扇控制且无法解锁
 *   smcfan get <key>        读任意键（调试用）
 * 写操作需要 root。
 */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <IOKit/IOKitLib.h>

#define KERNEL_INDEX_SMC     2
#define SMC_CMD_READ_BYTES   5
#define SMC_CMD_WRITE_BYTES  6
#define SMC_CMD_READ_KEYINFO 9

typedef unsigned char SMCBytes_t[32];

typedef struct { char major; char minor; char build; char reserved[1]; unsigned short release; } SMCKeyData_vers_t;
typedef struct { unsigned short version; unsigned short length; unsigned int cpuPLimit; unsigned int gpuPLimit; unsigned int memPLimit; } SMCKeyData_pLimitData_t;
typedef struct { unsigned int dataSize; unsigned int dataType; char dataAttributes; } SMCKeyData_keyInfo_t;
typedef struct {
    unsigned int key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    char result; char status; char data8;
    unsigned int data32;
    SMCBytes_t bytes;
} SMCKeyData_t;

typedef struct { char key[5]; unsigned int dataSize; char dataType[5]; SMCBytes_t bytes; } SMCVal_t;

static io_connect_t g_conn = 0;

static unsigned int str_to_fourcc(const char *s) {
    return ((unsigned int)s[0] << 24) | ((unsigned int)s[1] << 16) | ((unsigned int)s[2] << 8) | (unsigned int)s[3];
}
static void fourcc_to_str(unsigned int v, char *out) {
    out[0] = (v >> 24) & 0xff; out[1] = (v >> 16) & 0xff; out[2] = (v >> 8) & 0xff; out[3] = v & 0xff; out[4] = 0;
}

#ifdef SMCFAN_MOCK
#include "../tests/mock_smc.h"      /* 离线测试后端，发布构建不会定义该宏 */
#else
static kern_return_t smc_open(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) { fprintf(stderr, "error: AppleSMC service not found\n"); return kIOReturnError; }
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &g_conn);
    IOObjectRelease(svc);
    return kr;
}

static kern_return_t smc_call(SMCKeyData_t *in, SMCKeyData_t *out) {
    size_t outsize = sizeof(SMCKeyData_t);
    return IOConnectCallStructMethod(g_conn, KERNEL_INDEX_SMC, in, sizeof(SMCKeyData_t), out, &outsize);
}
#endif

static kern_return_t smc_read(const char *key, SMCVal_t *val) {
    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in)); memset(&out, 0, sizeof(out)); memset(val, 0, sizeof(*val));
    strncpy(val->key, key, 4); val->key[4] = 0;
    in.key = str_to_fourcc(key);
    in.data8 = SMC_CMD_READ_KEYINFO;
    kern_return_t kr = smc_call(&in, &out);
    if (kr != kIOReturnSuccess) return kr;
    if (out.result != 0) return kIOReturnNotFound;
    val->dataSize = out.keyInfo.dataSize;
    fourcc_to_str(out.keyInfo.dataType, val->dataType);
    in.keyInfo.dataSize = out.keyInfo.dataSize;
    in.data8 = SMC_CMD_READ_BYTES;
    kr = smc_call(&in, &out);
    if (kr != kIOReturnSuccess) return kr;
    if (out.result != 0) return kIOReturnNotFound;
    memcpy(val->bytes, out.bytes, sizeof(out.bytes));
    return kIOReturnSuccess;
}

static kern_return_t smc_write(const char *key, const unsigned char *bytes, unsigned int size) {
    SMCKeyData_t in, out;
    SMCVal_t cur;
    kern_return_t kr = smc_read(key, &cur);           /* 先读 keyInfo 校验键存在与长度 */
    if (kr != kIOReturnSuccess) return kr;
    if (cur.dataSize != size) { fprintf(stderr, "error: %s size mismatch (key=%u given=%u)\n", key, cur.dataSize, size); return kIOReturnBadArgument; }
    memset(&in, 0, sizeof(in)); memset(&out, 0, sizeof(out));
    in.key = str_to_fourcc(key);
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = size;
    memcpy(in.bytes, bytes, size);
    kr = smc_call(&in, &out);
    if (kr != kIOReturnSuccess) return kr;
    if (out.result != 0) { fprintf(stderr, "error: SMC write %s result=%d\n", key, out.result); return kIOReturnError; }
    return kIOReturnSuccess;
}

static float val_as_float(SMCVal_t *v) {
    if (strcmp(v->dataType, "flt ") == 0 && v->dataSize == 4) { float f; memcpy(&f, v->bytes, 4); return f; }
    if (strcmp(v->dataType, "ui8 ") == 0) return (float)v->bytes[0];
    if (strcmp(v->dataType, "ui16") == 0) return (float)((v->bytes[0] << 8) | v->bytes[1]);
    return -1.0f;
}

static int fan_count(void) {
    SMCVal_t v;
    if (smc_read("FNum", &v) != kIOReturnSuccess) return 0;
    return v.bytes[0];
}

static kern_return_t read_fan_mode(int fan, char key[5], SMCVal_t *val) {
    snprintf(key, 5, "F%dMd", fan);
    kern_return_t kr = smc_read(key, val);
    if (kr == kIOReturnNotFound) {
        key[2] = 'm';  /* M5 Max 使用 F%dmd；读写使用探测到的同一个键。 */
        kr = smc_read(key, val);
    }
    return kr;
}

static int cmd_probe(void) {
    int n = fan_count();
    printf("fans=%d\n", n);
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v; float ac=-1, tg=-1, mn=-1, mx=-1; int md=-1;
        snprintf(k, 5, "F%dAc", i); if (smc_read(k, &v) == kIOReturnSuccess) ac = val_as_float(&v);
        snprintf(k, 5, "F%dTg", i); if (smc_read(k, &v) == kIOReturnSuccess) tg = val_as_float(&v);
        snprintf(k, 5, "F%dMn", i); if (smc_read(k, &v) == kIOReturnSuccess) mn = val_as_float(&v);
        snprintf(k, 5, "F%dMx", i); if (smc_read(k, &v) == kIOReturnSuccess) mx = val_as_float(&v);
        if (read_fan_mode(i, k, &v) == kIOReturnSuccess) md = v.bytes[0];
        printf("fan%d actual=%.0f target=%.0f min=%.0f max=%.0f mode=%s mode_key=%s\n",
               i, ac, tg, mn, mx, md == 1 ? "manual" : md == 0 ? "auto" : md == 3 ? "system" : "?", k);
    }
    return 0;
}

/* ---- 控制权：解锁 / 接管 / 交还 --------------------------------------------
 * M3/M4 一代起，macOS 的 thermalmonitord 对风扇键启用"保护模式"：模式键读出 3
 *（系统热管理持有），此时直接写 F%dMd=1 / F%dTg 要么被拒，要么几分钟后被收回。
 * 需先把 Ftst（force test）置 1 让热管理让出风扇，稍候再写模式键；交还时先把各
 * 风扇模式写回 0，再清 Ftst。M5 一代没有 Ftst 键，直接写模式键即可。
 * 做法与 exelban/stats 的 unlockFanControl / resetFanControl 一致。
 * 2.7.x 及更早版本没有这一步：本机（Mac15,7）日志里 10 天 676 次"接管"、236 次
 * "system holds fan control (F0Md=3)"，每次被收回后风扇掉回最低转速、温度冲到 80°C。 */
#define FTST_KEY          "Ftst"
#define UNLOCK_TRIES      12          /* × UNLOCK_STEP_US ≈ 最长 6 秒 */
#define UNLOCK_STEP_US    500000

static int read_u8(const char *key, int *out) {
    SMCVal_t v;
    if (smc_read(key, &v) != kIOReturnSuccess) return 0;
    *out = v.bytes[0];
    return 1;
}

static int write_u8(const char *key, unsigned char b) {
    return smc_write(key, &b, 1) == kIOReturnSuccess;
}

/* 把所有风扇置为手动档；全部回读为 1 才算成功。模式键只在需要改变时写。 */
static int try_manual_all(int n) {
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v;
        if (read_fan_mode(i, k, &v) != kIOReturnSuccess) return 0;
        if (v.bytes[0] == 1) continue;
        if (!write_u8(k, 1)) return 0;
    }
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v;
        if (read_fan_mode(i, k, &v) != kIOReturnSuccess || v.bytes[0] != 1) return 0;
    }
    return 1;
}

/* 返回 0=已接管 1=出错 3=系统持有且解锁失败（调用方应礼让，不要硬抢）
 * 有 Ftst 键的机型一律先解锁再写模式键（与 stats 相同），不能"先直接写、写不进再
 * 解锁"：本机实测 M3 上不解锁的写入照样返回成功、风扇也转起来，只是几分钟后被
 * 热管理收回——"写成功"并不代表拿稳了控制权。 */
static int engage_manual(int n) {
    int ftst = 0;
    int has_ftst = read_u8(FTST_KEY, &ftst);
    if (!has_ftst) {                              /* M5 等无 Ftst 机型：直接写 */
        if (try_manual_all(n)) return 0;
        fprintf(stderr, "error: fan mode held by system, no %s key to unlock\n", FTST_KEY);
        return 3;
    }
    int unlocked_now = 0;
    if (ftst != 1) {
        if (!write_u8(FTST_KEY, 1)) { fprintf(stderr, "error: write %s failed\n", FTST_KEY); return 3; }
        unlocked_now = 1;
    }
    for (int t = 0; t <= UNLOCK_TRIES; t++) {
        if (try_manual_all(n)) {
            if (unlocked_now) printf("unlock=ftst wait_ms=%d\n", t * UNLOCK_STEP_US / 1000);
            return 0;
        }
        if (t < UNLOCK_TRIES) usleep(UNLOCK_STEP_US);   /* 等热管理让出风扇 */
    }
    /* 没拿到控制权：不要把测试标志留在那里，原样还给系统 */
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v;
        if (read_fan_mode(i, k, &v) == kIOReturnSuccess && v.bytes[0] == 1) write_u8(k, 0);
    }
    write_u8(FTST_KEY, 0);
    fprintf(stderr, "error: system keeps fan control after %s unlock\n", FTST_KEY);
    return 3;
}

static int cmd_set(float rpm) {
    int n = fan_count();
    if (n <= 0) { fprintf(stderr, "error: no fans\n"); return 1; }
#ifndef SMCFAN_MOCK
    if (geteuid() != 0) { fprintf(stderr, "error: need root\n"); return 1; }
#endif
    int rc = engage_manual(n);
    if (rc != 0) return rc;
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v; float mx = 0;
        snprintf(k, 5, "F%dMx", i); if (smc_read(k, &v) == kIOReturnSuccess) mx = val_as_float(&v);
        float target = rpm;
        if (mx > 0 && target > mx) target = mx;      /* 永不超过硬件上限 */
        if (target < 0) target = 0;
        /* 不强制抬到 F%dMn：实测（M4 Pro，标称最低 2317）固件并不强制该下限——
           写 1300/1800 精确跟随，写 0 完全停转。下限是否放开由守护进程按温度裕度与
           负载判定（见 fanctld 的低转区逻辑），此处只做硬件量程与非负校验。 */
        snprintf(k, 5, "F%dTg", i);
        if (smc_write(k, (unsigned char *)&target, 4) != kIOReturnSuccess) { fprintf(stderr, "error: write %s failed\n", k); return 1; }
        printf("fan%d -> manual %.0f rpm\n", i, target);
    }
    return 0;
}

static int cmd_auto(void) {
    int n = fan_count();
    int rc = 0;
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v;
        /* 还原自动是退出时的安全兜底：读失败（如唤醒后 SMC 短时锁定）也照样尝试写 0，
           不能因为读不到就放弃交还控制权。只有"读到了且已不是手动档"才跳过
           （0=自动，3=系统热管理持有，两者都已在系统手里）。
           读失败时 k 仍是正确的键名：read_fan_mode 只在"键不存在"时才换小写拼法。 */
        if (read_fan_mode(i, k, &v) == kIOReturnSuccess && v.bytes[0] != 1) {
            printf("fan%d already auto (mode=%d)\n", i, v.bytes[0]); continue;
        }
        if (!write_u8(k, 0)) { fprintf(stderr, "error: restore %s failed\n", k); rc = 1; }
        else printf("fan%d -> auto\n", i);
    }
    /* 模式都交还之后再清解锁标志（顺序同 stats 的 resetFanControl）。
       标志残留 = 系统热管理一直被旁路，必须清干净；读不到键（M1/M2/M5）则无事可做。 */
    int ftst = 0;
    if (read_u8(FTST_KEY, &ftst) && ftst != 0) {
        if (!write_u8(FTST_KEY, 0)) { fprintf(stderr, "error: clear %s failed\n", FTST_KEY); rc = 1; }
        else printf("%s -> 0\n", FTST_KEY);
    }
    return rc;
}

/* 一次调用给出守护进程每拍需要的全部读数（原先每拍要起 2~3 个进程分别读）。 */
static int cmd_status(void) {
    int n = fan_count();
    int ftst = -1;
    read_u8(FTST_KEY, &ftst);
    printf("fans=%d ftst=%d\n", n, ftst);
    for (int i = 0; i < n; i++) {
        char k[5]; SMCVal_t v; float ac = -1, tg = -1; int md = -1;
        snprintf(k, 5, "F%dAc", i); if (smc_read(k, &v) == kIOReturnSuccess) ac = val_as_float(&v);
        snprintf(k, 5, "F%dTg", i); if (smc_read(k, &v) == kIOReturnSuccess) tg = val_as_float(&v);
        if (read_fan_mode(i, k, &v) == kIOReturnSuccess) md = v.bytes[0];
        printf("fan%d actual=%.0f target=%.0f mode=%d\n", i, ac, tg, md);
    }
    return n > 0 ? 0 : 1;
}

int main(int argc, char *argv[]) {
    if (argc < 2) { fprintf(stderr, "usage: smcfan probe | status | set <rpm> | auto | get <key>\n"); return 2; }
    if (smc_open() != kIOReturnSuccess) { fprintf(stderr, "error: cannot open AppleSMC\n"); return 1; }
    int rc = 2;
    if (strcmp(argv[1], "probe") == 0) rc = cmd_probe();
    else if (strcmp(argv[1], "status") == 0) rc = cmd_status();
    else if (strcmp(argv[1], "set") == 0 && argc == 3) rc = cmd_set((float)atof(argv[2]));
    else if (strcmp(argv[1], "auto") == 0) rc = cmd_auto();
    else if (strcmp(argv[1], "poke") == 0 && argc == 4) {   /* 诊断用：写任意键 */
        SMCVal_t cur;
        if (smc_read(argv[2], &cur) != kIOReturnSuccess) { fprintf(stderr, "read %s failed\n", argv[2]); rc = 1; }
        else {
            double v = atof(argv[3]);
            unsigned char buf[8] = {0};
            unsigned int sz = cur.dataSize;
            if (strcmp(cur.dataType, "flt ") == 0) { float f = (float)v; memcpy(buf, &f, 4); sz = 4; }
            else if (sz == 1) buf[0] = (unsigned char)v;
            else if (sz == 2) { buf[0] = ((int)v >> 8) & 0xff; buf[1] = (int)v & 0xff; }
            rc = smc_write(argv[2], buf, sz) == kIOReturnSuccess ? 0 : 1;
            printf("poke %s = %g -> %s\n", argv[2], v, rc == 0 ? "ok" : "FAILED");
        }
    }
    else if (strcmp(argv[1], "get") == 0 && argc == 3) {
        SMCVal_t v;
        if (smc_read(argv[2], &v) == kIOReturnSuccess) {
            printf("%s type=%s size=%u value=%.1f raw=", argv[2], v.dataType, v.dataSize, val_as_float(&v));
            for (unsigned i = 0; i < v.dataSize; i++) printf("%02x", v.bytes[i]);
            printf("\n"); rc = 0;
        } else { fprintf(stderr, "error: read %s failed\n", argv[2]); rc = 1; }
    }
    IOServiceClose(g_conn);
    return rc;
}
