/*
 * mt6379_vbat_hook.c — Runtime kernel kprobe suite for vivo X300 Pro (Android 16 GKI 6.12.23)
 *
 * Hooks vfcs_sh366101 in kernel space:
 *   1. fg_read_volt+0xa8        -> replaces bogus ~5.8V with real MT6379 PMIC ADC VBAT
 *                                  (polled every 500ms from primary_chg prop=69), or sim_vbat_mv
 *   2. fg_read_current+0xa8     -> injects real battery current (ext_ibat_ma) or sim_ibat_ma
 *   3. fg_read_soc+0xa8         -> injects OCV-computed SOC (ext_soc) so ex_fg_soc != 100
 *   4. fg_read_temperature+0x7c -> injects sim_tbat_deci ONLY when != -9999 (for OTP testing)
 *
 * Sysfs parameters under /sys/module/mt6379_vbat_hook/parameters/:
 *   ext_ibat_ma   (rw, default 0)     : live battery current in mA (positive = charging)
 *   ext_soc       (rw, default -1)    : live SOC 0..100 (-1 = pass through)
 *   sim_vbat_mv   (rw, default 0)     : fault sim VBAT in mV (0 = disabled)
 *   sim_ibat_ma   (rw, default 0)     : fault sim IBAT in mA (0 = disabled)
 *   sim_tbat_deci (rw, default -9999) : fault sim temp in 0.1 C (-9999 = disabled)
 */
typedef unsigned char u8;
typedef signed char s8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long u64;
typedef long s64;

#define NULL ((void *)0)
#define WORK_CPU_UNBOUND 0x20
#define WORK_DATA_INIT   0xfffffffe00000ULL
#define TIMER_FLAGS      0x200000U
#define POLL_JIFFIES     125UL /* 500 ms at CONFIG_HZ=250 */

struct list_head {
    struct list_head *next, *prev;
};

struct hlist_node {
    struct hlist_node *next, **pprev;
};

struct pt_regs {
    u64 regs[31];
    u64 sp;
    u64 pc;
    u64 pstate;
};

struct kprobe;
typedef int (*kprobe_pre_handler_t)(struct kprobe *, struct pt_regs *);
typedef void (*kprobe_post_handler_t)(struct kprobe *, struct pt_regs *, unsigned long);

struct kprobe {
    struct hlist_node hlist;        /* 0x00 */
    struct list_head list;          /* 0x10 */
    unsigned long nmissed;          /* 0x20 */
    void *addr;                     /* 0x28 */
    const char *symbol_name;        /* 0x30 */
    unsigned int offset;            /* 0x38 */
    unsigned int _pad3c;            /* 0x3c */
    kprobe_pre_handler_t pre_handler;   /* 0x40 */
    kprobe_post_handler_t post_handler; /* 0x48 */
    u8 rest[0x80 - 0x50];           /* 0x50..0x80 */
};

struct work_struct;
typedef void (*work_func_t)(struct work_struct *work);

struct work_struct {
    u64 data;                       /* 0x00 */
    struct list_head entry;         /* 0x08 */
    work_func_t func;               /* 0x18 */
};

struct timer_list {
    u8 raw[0x40];
};

struct delayed_work {
    struct work_struct work;        /* 0x00 */
    struct timer_list timer;        /* 0x20 */
    u8 rest[0x80];
};

struct power_supply;
union power_supply_propval {
    int intval;
    const char *strval;
};

struct workqueue_struct;
struct kernel_param_ops;
struct module_stub;

struct kernel_param {
    const char *name;
    struct module_stub *mod;
    const struct kernel_param_ops *ops;
    const u16 perm;
    s8 level;
    u8 flags;
    void *arg;
};

extern int _printk(const char *fmt, ...);
extern int register_kprobe(struct kprobe *p);
extern void unregister_kprobe(struct kprobe *p);
extern struct power_supply *power_supply_get_by_name(const char *name);
extern int power_supply_get_property(struct power_supply *psy, int psp,
                                     union power_supply_propval *val);
extern struct workqueue_struct *system_wq;
extern void delayed_work_timer_fn(struct timer_list *t);
extern void init_timer_key(struct timer_list *timer,
                           void (*func)(struct timer_list *),
                           unsigned int flags,
                           const char *name, void *key);
extern int queue_delayed_work_on(int cpu, struct workqueue_struct *wq,
                                 struct delayed_work *dwork,
                                 unsigned long delay);
extern int cancel_delayed_work_sync(struct delayed_work *dwork);
extern const struct kernel_param_ops param_ops_int;

/* Exact GKI 6.12.23 struct module layout */
struct module_stub {
    u8 pad0[0x18];
    char name[56];
    u8 pad1[0x188 - 0x18 - 56];
    int (*init)(void);
    u8 pad2[0x5f8 - 0x188 - 8];
    void (*exit)(void);
    u8 pad3[0x640 - 0x5f8 - 8];
} __attribute__((aligned(64)));

int init_module(void);
void cleanup_module(void);

struct module_stub __this_module
__attribute__((section(".gnu.linkonce.this_module"), used)) = {
    .name = "mt6379_vbat_hook",
    .init = init_module,
    .exit = cleanup_module,
};

struct modversion_info {
    u64 crc;
    char name[56];
};

static const struct modversion_info ____versions[]
__attribute__((section("__versions"), used, aligned(8))) = {
    { 0xe976b219, "module_layout" },
    { 0x16b5b21d, "_printk" },
    { 0xcca4d86f, "register_kprobe" },
    { 0x1d045bd3, "unregister_kprobe" },
    { 0x4c5ea0f6, "power_supply_get_by_name" },
    { 0xb7cfc328, "power_supply_get_property" },
    { 0x571c73d5, "system_wq" },
    { 0xb0f9b474, "delayed_work_timer_fn" },
    { 0x534026f3, "init_timer_key" },
    { 0xbb4f284a, "queue_delayed_work_on" },
    { 0x22a4e35b, "cancel_delayed_work_sync" },
    { 0xfc32a8b7, "param_ops_int" },
};

static const char __mi_license[] __attribute__((section(".modinfo"), used, aligned(1))) =
    "license=GPL";
static const char __mi_name[] __attribute__((section(".modinfo"), used, aligned(1))) =
    "name=mt6379_vbat_hook";
static const char __mi_vermagic[] __attribute__((section(".modinfo"), used, aligned(1))) =
    "vermagic=6.12.23-android16-5-g9f42505223da-4k SMP preempt mod_unload modversions aarch64";
static const char __mi_scmver[] __attribute__((section(".modinfo"), used, aligned(1))) =
    "scmversion=android16-5-g9f42505223da";

/* Writable module parameters */
static int ext_ibat_ma = 0;
static int ext_soc = -1;
static int sim_vbat_mv = 0;
static int sim_ibat_ma = 0;
static int sim_tbat_deci = -9999;
static int poll_seq = 0;
static int poll_fail_cnt = 0;
static int ir_comp_mohm = 25; /* conservative BTB+trace IR comp for high-current FlashCharge (>3A) */

#define DEFINE_INT_PARAM(var) \
    static const char __param_str_##var[] = #var; \
    static const struct kernel_param __param_##var \
    __attribute__((used, section("__param"), aligned(8))) = { \
        .name = __param_str_##var, \
        .mod = &__this_module, \
        .ops = &param_ops_int, \
        .perm = 0644, \
        .level = -1, \
        .flags = 0, \
        .arg = &var, \
    }

DEFINE_INT_PARAM(ext_ibat_ma);
DEFINE_INT_PARAM(ext_soc);
DEFINE_INT_PARAM(sim_vbat_mv);
DEFINE_INT_PARAM(sim_ibat_ma);
DEFINE_INT_PARAM(sim_tbat_deci);
DEFINE_INT_PARAM(poll_seq);
DEFINE_INT_PARAM(poll_fail_cnt);
DEFINE_INT_PARAM(ir_comp_mohm);

static struct power_supply *g_primary_chg;
static int g_calibrate_prop = -1;
static int g_cached_vbat_mv;
static int g_stopping;
static int g_kp_volt_ok, g_kp_curr_ok, g_kp_soc_ok, g_kp_temp_ok, g_kp_fcc_ok, g_kp_rmc_ok;
static struct delayed_work g_poll_dwork;
static struct kprobe g_kp_volt, g_kp_curr, g_kp_soc, g_kp_temp, g_kp_fcc, g_kp_rmc;

#define BB20_FCC_MAH 6510

static void read_pmic_vbat_once(void)
{
    union power_supply_propval val;

    if (!g_primary_chg || g_calibrate_prop < 0)
        return;

    val.intval = 0;
    if (power_supply_get_property(g_primary_chg, g_calibrate_prop, &val) == 0 &&
        val.intval >= 2500 && val.intval <= 4800) {
        __atomic_store_n(&g_cached_vbat_mv, val.intval, __ATOMIC_RELAXED);
        __atomic_store_n(&poll_fail_cnt, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&poll_seq, __atomic_load_n(&poll_seq, __ATOMIC_RELAXED) + 1, __ATOMIC_RELAXED);
    } else {
        __atomic_store_n(&poll_fail_cnt, __atomic_load_n(&poll_fail_cnt, __ATOMIC_RELAXED) + 1, __ATOMIC_RELAXED);
    }
}

static void poll_vbat_work(struct work_struct *work)
{
    (void)work;
    if (__atomic_load_n(&g_stopping, __ATOMIC_ACQUIRE))
        return;

    read_pmic_vbat_once();

    if (!__atomic_load_n(&g_stopping, __ATOMIC_ACQUIRE))
        queue_delayed_work_on(WORK_CPU_UNBOUND, system_wq, &g_poll_dwork, POLL_JIFFIES);
}

/* vfcs_sh366101:fg_read_volt+0xa8 -> str w8, [x19, #1068] */
static int kp_volt_pre(struct kprobe *p, struct pt_regs *regs)
{
    int sim = __atomic_load_n(&sim_vbat_mv, __ATOMIC_RELAXED);
    int mv;
    (void)p;
    if (sim > 0) {
        mv = sim;
    } else {
        int ibat = __atomic_load_n(&ext_ibat_ma, __ATOMIC_RELAXED);
        int mohm = __atomic_load_n(&ir_comp_mohm, __ATOMIC_RELAXED);
        mv = __atomic_load_n(&g_cached_vbat_mv, __ATOMIC_RELAXED);
        if (ibat > 3000 && mohm > 0 && mohm <= 60) {
            int comp = (ibat * mohm) / 1000;
            if (comp > 300)
                comp = 300;
            mv -= comp;
        }
    }
    if (mv >= 2000 && mv <= 6000)
        regs->regs[8] = (u64)(u32)mv;
    return 0;
}

/* vfcs_sh366101:fg_read_current+0xa8 -> str w8, [x19, #1088] */
static int kp_curr_pre(struct kprobe *p, struct pt_regs *regs)
{
    int sim = __atomic_load_n(&sim_ibat_ma, __ATOMIC_RELAXED);
    int ma = (sim != 0) ? sim : __atomic_load_n(&ext_ibat_ma, __ATOMIC_RELAXED);
    (void)p;
    regs->regs[8] = (u64)(s64)ma;
    return 0;
}

/* vfcs_sh366101:fg_read_soc+0xa8 -> str w8, [x19, #312] */
static int kp_soc_pre(struct kprobe *p, struct pt_regs *regs)
{
    int soc = __atomic_load_n(&ext_soc, __ATOMIC_RELAXED);
    (void)p;
    if (soc >= 0 && soc <= 100)
        regs->regs[8] = (u64)(u32)soc;
    return 0;
}

/* vfcs_sh366101:fg_read_temperature+0x7c -> str w8, [x20, x21] */
static int kp_temp_pre(struct kprobe *p, struct pt_regs *regs)
{
    int sim = __atomic_load_n(&sim_tbat_deci, __ATOMIC_RELAXED);
    (void)p;
    if (sim != -9999)
        regs->regs[8] = (u64)(s64)sim;
    return 0;
}

/* vfcs_sh366101:fg_read_fcc+0xa8 -> str w8, [x19, #1028] (mAh) */
static int kp_fcc_pre(struct kprobe *p, struct pt_regs *regs)
{
    (void)p;
    regs->regs[8] = (u64)BB20_FCC_MAH;
    return 0;
}

/* vfcs_sh366101:fg_read_rmc+0xa8 -> str w8, [x19, #1032] (mAh) */
static int kp_rmc_pre(struct kprobe *p, struct pt_regs *regs)
{
    int soc = __atomic_load_n(&ext_soc, __ATOMIC_RELAXED);
    (void)p;
    if (soc >= 0 && soc <= 100)
        regs->regs[8] = (u64)((BB20_FCC_MAH * soc) / 100);
    return 0;
}

int __attribute__((section(".init.text"))) init_module(void)
{
    static const int cand_props[] = { 69, 70, 68, 71 };
    union power_supply_propval val;
    int i, rc;

    g_primary_chg = power_supply_get_by_name("primary_chg");
    if (!g_primary_chg) {
        _printk("\x01" "3mt6379_vbat_hook: primary_chg not found\n");
        return -19;
    }

    for (i = 0; i < (int)(sizeof(cand_props) / sizeof(cand_props[0])); i++) {
        val.intval = 0;
        if (power_supply_get_property(g_primary_chg, cand_props[i], &val) == 0 &&
            val.intval >= 2500 && val.intval <= 4800) {
            g_calibrate_prop = cand_props[i];
            __atomic_store_n(&g_cached_vbat_mv, val.intval, __ATOMIC_RELAXED);
            break;
        }
    }

    if (g_calibrate_prop < 0) {
        _printk("\x01" "3mt6379_vbat_hook: could not locate CALIBRATE vbat property\n");
        return -22;
    }

    g_poll_dwork.work.data = WORK_DATA_INIT;
    g_poll_dwork.work.entry.next = &g_poll_dwork.work.entry;
    g_poll_dwork.work.entry.prev = &g_poll_dwork.work.entry;
    g_poll_dwork.work.func = poll_vbat_work;
    init_timer_key(&g_poll_dwork.timer, delayed_work_timer_fn, TIMER_FLAGS, NULL, NULL);

    g_kp_volt.symbol_name = "vfcs_sh366101:fg_read_volt";
    g_kp_volt.offset = 0xa8;
    g_kp_volt.pre_handler = kp_volt_pre;
    rc = register_kprobe(&g_kp_volt);
    if (rc < 0) {
        _printk("\x01" "3mt6379_vbat_hook: register_kprobe(volt) failed (%d)\n", rc);
        return rc;
    }
    g_kp_volt_ok = 1;

    g_kp_curr.symbol_name = "vfcs_sh366101:fg_read_current";
    g_kp_curr.offset = 0xa8;
    g_kp_curr.pre_handler = kp_curr_pre;
    if (register_kprobe(&g_kp_curr) == 0)
        g_kp_curr_ok = 1;

    g_kp_soc.symbol_name = "vfcs_sh366101:fg_read_soc";
    g_kp_soc.offset = 0xa8;
    g_kp_soc.pre_handler = kp_soc_pre;
    if (register_kprobe(&g_kp_soc) == 0)
        g_kp_soc_ok = 1;

    g_kp_temp.symbol_name = "vfcs_sh366101:fg_read_temperature";
    g_kp_temp.offset = 0x7c;
    g_kp_temp.pre_handler = kp_temp_pre;
    if (register_kprobe(&g_kp_temp) == 0)
        g_kp_temp_ok = 1;

    g_kp_fcc.symbol_name = "vfcs_sh366101:fg_read_fcc";
    g_kp_fcc.offset = 0xa8;
    g_kp_fcc.pre_handler = kp_fcc_pre;
    if (register_kprobe(&g_kp_fcc) == 0)
        g_kp_fcc_ok = 1;

    g_kp_rmc.symbol_name = "vfcs_sh366101:fg_read_rmc";
    g_kp_rmc.offset = 0xa8;
    g_kp_rmc.pre_handler = kp_rmc_pre;
    if (register_kprobe(&g_kp_rmc) == 0)
        g_kp_rmc_ok = 1;

    queue_delayed_work_on(WORK_CPU_UNBOUND, system_wq, &g_poll_dwork, POLL_JIFFIES);
    _printk("\x01" "6mt6379_vbat_hook: v3 active (vbat=%dmV hooks: v=%d i=%d s=%d t=%d fcc=%d rmc=%d)\n",
            __atomic_load_n(&g_cached_vbat_mv, __ATOMIC_RELAXED),
            g_kp_volt_ok, g_kp_curr_ok, g_kp_soc_ok, g_kp_temp_ok, g_kp_fcc_ok, g_kp_rmc_ok);
    return 0;
}

void __attribute__((section(".exit.text"))) cleanup_module(void)
{
    __atomic_store_n(&g_stopping, 1, __ATOMIC_RELEASE);
    if (g_kp_rmc_ok)  unregister_kprobe(&g_kp_rmc);
    if (g_kp_fcc_ok)  unregister_kprobe(&g_kp_fcc);
    if (g_kp_temp_ok) unregister_kprobe(&g_kp_temp);
    if (g_kp_soc_ok)  unregister_kprobe(&g_kp_soc);
    if (g_kp_curr_ok) unregister_kprobe(&g_kp_curr);
    if (g_kp_volt_ok) unregister_kprobe(&g_kp_volt);
    cancel_delayed_work_sync(&g_poll_dwork);
    _printk("\x01" "6mt6379_vbat_hook: v3 unloaded\n");
}
