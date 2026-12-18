/*
 * mock_smc.h — smcfan 的离线测试后端（仅 -DSMCFAN_MOCK 时编入，绝不进发布产物）。
 * 用一个状态文件（环境变量 SMCFAN_MOCK_STATE）模拟 AppleSMC 的风扇键，好让
 * "解锁 → 接管 → 交还"这套写入逻辑在没有 root、不碰真实硬件的情况下被验证。
 *
 * 状态文件每行: <4字符键> <数值>。以 '!' 开头的是模型参数而不是 SMC 键：
 *   !mdl  1 = 无 Ftst 的宽松机型（直接写即可）
 *         2 = M1/M2（有 Ftst 键但热管理不强制，写不写都行）
 *         3 = M3/M4 严格（Ftst=0 时模式/目标写入被拒）
 *         4 = M3/M4 宽松（Ftst=0 时写入成功，但下一次进程调用前被热管理收回成 3）
 *         5 = M5（无 Ftst，模式键是小写 F%dmd，直接写即可）
 *   !grc  置 Ftst=1 后热管理还要"拖"几次模式写入才让出（每次被拒减 1）
 *   !own  0/1 Ftst 解锁后热管理是否仍然拒不让出（模拟解锁无效的固件）
 */
#include <ctype.h>

#define MOCK_MAX 64
static struct { char key[5]; double val; } mk[MOCK_MAX];
static int mk_n = 0;

static double *mock_find(const char *key) {
    for (int i = 0; i < mk_n; i++) if (strncmp(mk[i].key, key, 4) == 0) return &mk[i].val;
    return NULL;
}
static double mock_get(const char *key, double dflt) { double *p = mock_find(key); return p ? *p : dflt; }
static void mock_set(const char *key, double v) {
    double *p = mock_find(key);
    if (p) { *p = v; return; }
    if (mk_n < MOCK_MAX) { memcpy(mk[mk_n].key, key, 4); mk[mk_n].key[4] = 0; mk[mk_n].val = v; mk_n++; }
}
static void mock_save(void) {
    const char *path = getenv("SMCFAN_MOCK_STATE");
    FILE *f = path ? fopen(path, "w") : NULL;
    if (!f) return;
    for (int i = 0; i < mk_n; i++) fprintf(f, "%s %g\n", mk[i].key, mk[i].val);
    fclose(f);
}
static int mock_is_mode_key(const char *k) { return k[0] == 'F' && isdigit((unsigned char)k[1]) && (k[2] == 'M' || k[2] == 'm') && k[3] == 'd'; }
static int mock_is_fan_key(const char *k, const char *suffix) { return k[0] == 'F' && isdigit((unsigned char)k[1]) && strncmp(k + 2, suffix, 2) == 0; }

static kern_return_t smc_open(void) {
    const char *path = getenv("SMCFAN_MOCK_STATE");
    FILE *f = path ? fopen(path, "r") : NULL;
    if (!f) { fprintf(stderr, "mock: cannot open SMCFAN_MOCK_STATE\n"); return kIOReturnError; }
    char k[16]; double v;
    while (fscanf(f, "%15s %lf", k, &v) == 2) mock_set(k, v);
    fclose(f);
    /* 宽松模型：上一次调用留下的"未解锁的手动档"在这次调用开始前被热管理收回 */
    if ((int)mock_get("!mdl", 1) == 4 && (int)mock_get("Ftst", 0) == 0) {
        for (int i = 0; i < mk_n; i++)
            if (mock_is_mode_key(mk[i].key) && (int)mk[i].val == 1) {
                char t[5]; mk[i].val = 3;
                snprintf(t, 5, "F%cTg", mk[i].key[1]); mock_set(t, 0);
                snprintf(t, 5, "F%cAc", mk[i].key[1]); mock_set(t, 0);
            }
    }
    atexit(mock_save);
    g_conn = 1;
    return kIOReturnSuccess;
}

static kern_return_t smc_call(SMCKeyData_t *in, SMCKeyData_t *out) {
    char key[5]; fourcc_to_str(in->key, key);
    int model = (int)mock_get("!mdl", 1);
    double *slot = mock_find(key);
    memset(out, 0, sizeof(*out));
    if (!slot || key[0] == '!') { out->result = (char)0x84; return kIOReturnSuccess; }   /* key not found */
    int is_flt = !(mock_is_mode_key(key) || strcmp(key, "Ftst") == 0 || strcmp(key, "FNum") == 0);
    if (in->data8 == SMC_CMD_READ_KEYINFO) {
        out->keyInfo.dataSize = is_flt ? 4 : 1;
        out->keyInfo.dataType = str_to_fourcc(is_flt ? "flt " : "ui8 ");
        return kIOReturnSuccess;
    }
    if (in->data8 == SMC_CMD_READ_BYTES) {
        if (is_flt) { float f = (float)*slot; memcpy(out->bytes, &f, 4); }
        else out->bytes[0] = (unsigned char)*slot;
        return kIOReturnSuccess;
    }
    if (in->data8 != SMC_CMD_WRITE_BYTES) return kIOReturnBadArgument;
    double v;
    if (is_flt) { float f; memcpy(&f, in->bytes, 4); v = f; } else v = in->bytes[0];
    int locked = (model == 3 || model == 4);            /* 这一代有 thermalmonitord 保护 */
    int ftst = (int)mock_get("Ftst", 0);
    if (strcmp(key, "Ftst") == 0) {
        *slot = v;
        if (v == 0 && locked)                           /* 清标志：热管理立刻收回所有风扇 */
            for (int i = 0; i < mk_n; i++) if (mock_is_mode_key(mk[i].key)) mk[i].val = 3;
        return kIOReturnSuccess;
    }
    if (mock_is_mode_key(key)) {
        if (v == 1 && locked) {
            if (model == 3 && ftst == 0) { out->result = (char)0x85; return kIOReturnSuccess; }
            if (ftst == 1) {
                if ((int)mock_get("!own", 0) == 1) { out->result = (char)0x85; return kIOReturnSuccess; }
                double g = mock_get("!grc", 0);
                if (g > 0) { mock_set("!grc", g - 1); out->result = (char)0x85; return kIOReturnSuccess; }
            }
        }
        *slot = (v == 0 && locked) ? 3 : v;             /* 写 0 = 还给热管理，读出为 3 */
        return kIOReturnSuccess;
    }
    if (mock_is_fan_key(key, "Tg")) {
        char mkey[5]; snprintf(mkey, 5, "F%c%sd", key[1], model == 5 ? "m" : "M");
        if ((int)mock_get(mkey, 0) != 1) { out->result = (char)0x85; return kIOReturnSuccess; }
        *slot = v;
        char a[5]; snprintf(a, 5, "F%cAc", key[1]); mock_set(a, v);
        return kIOReturnSuccess;
    }
    out->result = (char)0x85;                           /* 其它键只读 */
    return kIOReturnSuccess;
}
