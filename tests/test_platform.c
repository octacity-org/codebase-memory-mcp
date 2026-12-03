/*
 * test_platform.c — RED phase tests for foundation/platform.
 */
#include "test_framework.h"
#include "../src/foundation/compat.h" /* cbm_setenv / cbm_unsetenv (Windows-portable) */
#include "../src/foundation/compat_regex.h"
#include "../src/foundation/constants.h"
#include "../src/foundation/platform.h"
#include "../src/foundation/system_info_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef __linux__
/* Linux-only cgroup tests need stdio for FILE*, stdlib for mkdtemp,
 * string for strncpy/strchr, sys/stat for mkdir, dirent for the
 * shell-free recursive teardown. */
#include <dirent.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#endif

TEST(platform_now_ns) {
    uint64_t t1 = cbm_now_ns();
    ASSERT_GT(t1, 0);
    /* Busy-wait a tiny bit */
    for (volatile int i = 0; i < 100000; i++) {}
    uint64_t t2 = cbm_now_ns();
    ASSERT_GT(t2, t1);
    PASS();
}

TEST(platform_now_ms) {
    uint64_t t1 = cbm_now_ms();
    ASSERT_GT(t1, 0);
    PASS();
}

TEST(platform_nprocs) {
    int n = cbm_nprocs();
    ASSERT_GT(n, 0);
    ASSERT_LT(n, 10000); /* sanity */
    PASS();
}

TEST(platform_file_exists) {
    /* This test file should exist */
    ASSERT_TRUE(cbm_file_exists("tests/test_platform.c"));
    ASSERT_FALSE(cbm_file_exists("nonexistent_file_xyz.txt"));
    PASS();
}

TEST(platform_is_dir) {
    ASSERT_TRUE(cbm_is_dir("tests"));
    ASSERT_FALSE(cbm_is_dir("tests/test_platform.c"));
    ASSERT_FALSE(cbm_is_dir("nonexistent_dir"));
    PASS();
}

TEST(platform_file_size) {
    int64_t sz = cbm_file_size("tests/test_platform.c");
    ASSERT_GT(sz, 0);
    ASSERT_EQ(cbm_file_size("nonexistent_file_xyz.txt"), -1);
    PASS();
}

TEST(platform_mmap) {
    /* mmap this test file and verify first bytes */
    size_t sz = 0;
    void *data = cbm_mmap_read("tests/test_platform.c", &sz);
    ASSERT_NOT_NULL(data);
    ASSERT_GT(sz, 0);
    /* First line should be the comment */
    ASSERT(memcmp(data, "/*", 2) == 0);
    cbm_munmap(data, sz);
    PASS();
}

TEST(platform_mmap_nonexistent) {
    size_t sz = 0;
    void *data = cbm_mmap_read("nonexistent_xyz.txt", &sz);
    ASSERT_NULL(data);
    PASS();
}

/*
 * CBM_WORKERS env override for cbm_default_worker_count.
 *
 * Containers running cbm on a host with more CPUs than the cgroup's
 * effective quota currently see ~host_cpu workers spawned because
 * sysconf(_SC_NPROCESSORS_ONLN) is not cgroup-aware (see GitHub
 * issue for the cgroup-detection ask). CBM_WORKERS is the smaller,
 * explicit-override path that ships independently.
 */
TEST(platform_default_workers_env_override) {
    cbm_setenv("CBM_WORKERS", "4", 1);
    int n = cbm_default_worker_count(true);
    ASSERT_EQ(n, 4);
    /* initial=false should also honor the explicit override. */
    int m = cbm_default_worker_count(false);
    ASSERT_EQ(m, 4);
    cbm_unsetenv("CBM_WORKERS");
    PASS();
}

TEST(platform_default_workers_env_zero_is_one_worker) {
    cbm_setenv("CBM_WORKERS", "0", 1);
    ASSERT_EQ(cbm_default_worker_count(true), 1);
    ASSERT_EQ(cbm_default_worker_count(false), 1);
    cbm_unsetenv("CBM_WORKERS");
    PASS();
}

TEST(platform_default_workers_env_invalid) {
    /* Negative values, values above 256, and non-numeric strings
     * fall back to the sysconf-derived default. */
    int baseline = cbm_default_worker_count(true);
    ASSERT_GT(baseline, 0);

    cbm_setenv("CBM_WORKERS", "-1", 1);
    ASSERT_EQ(cbm_default_worker_count(true), baseline);

    cbm_setenv("CBM_WORKERS", "9999", 1);
    ASSERT_EQ(cbm_default_worker_count(true), baseline);

    cbm_setenv("CBM_WORKERS", "not-a-number", 1);
    ASSERT_EQ(cbm_default_worker_count(true), baseline);

    cbm_unsetenv("CBM_WORKERS");
    PASS();
}

TEST(platform_default_workers_env_unset) {
    /* When CBM_WORKERS is unset the result matches today's behaviour
     * (info.total_cores for initial=true, perf_cores-1 for false). */
    cbm_unsetenv("CBM_WORKERS");
    cbm_system_info_t info = cbm_system_info();
    ASSERT_EQ(cbm_default_worker_count(true), info.total_cores);
    PASS();
}

/* ── cgroup-aware detection (Linux only) ─────────────────────────── */

#ifdef __linux__

/* Create a unique tmp directory the caller will own; returns 0 on success. */
static int cgroup_test_setup(char *root, size_t root_sz) {
    strncpy(root, "/tmp/cbm_cgroup_test_XXXXXX", root_sz);
    return mkdtemp(root) != NULL ? 0 : -1;
}

/* Write `content` to "<root>/<relpath>". Creates parent subdir if needed.
 * Returns 0 on success, -1 on any failure. */
static int cgroup_test_write(const char *root, const char *relpath, const char *content) {
    char path[1024];
    const char *slash = strchr(relpath, '/');
    if (slash != NULL) {
        char subdir[1024];
        size_t n = (size_t)(slash - relpath);
        if (n >= sizeof(subdir)) {
            return -1;
        }
        memcpy(subdir, relpath, n);
        subdir[n] = '\0';
        snprintf(path, sizeof(path), "%s/%s", root, subdir);
        (void)mkdir(path, S_IRWXU);
    }
    snprintf(path, sizeof(path), "%s/%s", root, relpath);
    FILE *fp = fopen(path, "we");
    if (fp == NULL) {
        return -1;
    }
    size_t n = strlen(content);
    int rc = (fwrite(content, 1, n, fp) == n) ? 0 : -1;
    fclose(fp);
    return rc;
}

/* Recursively remove a tmp dir created by cgroup_test_setup. Best-effort.
 * Uses opendir/unlink/rmdir rather than system("rm -rf ...") to avoid
 * spawning a shell from the test binary. */
static void cgroup_test_teardown(const char *root) {
    DIR *d = opendir(root);
    if (d != NULL) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
                continue;
            }
            char child[1024];
            snprintf(child, sizeof(child), "%s/%s", root, ent->d_name);
            struct stat st;
            if (stat(child, &st) == 0 && S_ISDIR(st.st_mode)) {
                cgroup_test_teardown(child); /* recurse into subdir */
            } else {
                (void)unlink(child);
            }
        }
        closedir(d);
    }
    (void)rmdir(root);
}

TEST(cgroup_v2_cpu_quota) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* 200ms quota in a 100ms period → 2 effective CPUs. */
    ASSERT_EQ(cgroup_test_write(root, "cpu.max", "200000 100000\n"), 0);
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), 2);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v2_cpu_quota_rounds_up) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* 150ms quota / 100ms period = 1.5 → ceil = 2. */
    ASSERT_EQ(cgroup_test_write(root, "cpu.max", "150000 100000\n"), 0);
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), 2);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v2_cpu_unlimited) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    ASSERT_EQ(cgroup_test_write(root, "cpu.max", "max 100000\n"), 0);
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), -1);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v1_cpu_quota) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    ASSERT_EQ(cgroup_test_write(root, "cpu/cpu.cfs_quota_us", "200000"), 0);
    ASSERT_EQ(cgroup_test_write(root, "cpu/cpu.cfs_period_us", "100000"), 0);
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), 2);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v1_cpu_unlimited) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* quota=-1 is the cgroup-v1 sentinel for "no quota". */
    ASSERT_EQ(cgroup_test_write(root, "cpu/cpu.cfs_quota_us", "-1"), 0);
    ASSERT_EQ(cgroup_test_write(root, "cpu/cpu.cfs_period_us", "100000"), 0);
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), -1);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_no_cpu_files) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* Empty tmp dir: no v2 file, no v1 file → fall through to sysconf. */
    ASSERT_EQ(cbm_detect_cgroup_cpus(root), -1);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v2_mem) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* 2 GiB. */
    ASSERT_EQ(cgroup_test_write(root, "memory.max", "2147483648\n"), 0);
    ASSERT_EQ(cbm_detect_cgroup_mem(root), (size_t)2147483648UL);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v2_mem_unlimited) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    ASSERT_EQ(cgroup_test_write(root, "memory.max", "max\n"), 0);
    ASSERT_EQ(cbm_detect_cgroup_mem(root), (size_t)0);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v1_mem) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* 1 GiB. */
    ASSERT_EQ(cgroup_test_write(root, "memory/memory.limit_in_bytes", "1073741824"), 0);
    ASSERT_EQ(cbm_detect_cgroup_mem(root), (size_t)1073741824UL);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_v1_mem_unlimited_sentinel) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    /* cgroup v1 reports a huge near-ULLONG_MAX value when unlimited
     * (PAGE_COUNTER_MAX). Our parser treats anything >= ULLONG_MAX/2
     * as effectively unlimited. */
    ASSERT_EQ(cgroup_test_write(root, "memory/memory.limit_in_bytes", "9223372036854775807"), 0);
    ASSERT_EQ(cbm_detect_cgroup_mem(root), (size_t)0);
    cgroup_test_teardown(root);
    PASS();
}

TEST(cgroup_no_mem_files) {
    char root[64];
    ASSERT_EQ(cgroup_test_setup(root, sizeof(root)), 0);
    ASSERT_EQ(cbm_detect_cgroup_mem(root), (size_t)0);
    cgroup_test_teardown(root);
    PASS();
}

#endif /* __linux__ */

/* cbm_env_long reads a whole number, or says it could not (upstream
 * 6b801eec). atoi/atol answer 0 for text they cannot read, and 0 is a real
 * setting wherever this project reads a number from the environment. */
TEST(platform_env_long_reads_a_clean_number) {
    const char *name = "CBM_TEST_ENV_LONG";
    char *saved = getenv(name) ? strdup(getenv(name)) : NULL;
    long out = 0;

    ASSERT_EQ(cbm_setenv(name, "42", 1), 0);
    ASSERT_TRUE(cbm_env_long(name, &out));
    ASSERT_EQ(out, 42);

    ASSERT_EQ(cbm_setenv(name, "0", 1), 0);
    out = 999;
    ASSERT_TRUE(cbm_env_long(name, &out));
    ASSERT_EQ(out, 0);

    ASSERT_EQ(cbm_setenv(name, "-7", 1), 0);
    ASSERT_TRUE(cbm_env_long(name, &out));
    ASSERT_EQ(out, -7);

    if (saved) {
        (void)cbm_setenv(name, saved, 1);
        free(saved);
    } else {
        (void)cbm_unsetenv(name);
    }
    PASS();
}

TEST(platform_env_long_refuses_what_it_cannot_read) {
    const char *name = "CBM_TEST_ENV_LONG";
    char *saved = getenv(name) ? strdup(getenv(name)) : NULL;

    const char *unreadable[] = {
        "abc",  "30s",  " 30", "30 ", "",    "1e3",
        "0x10", "+ 30", "--3", "3.5", "99999999999999999999999999",
    };
    for (size_t i = 0; i < sizeof(unreadable) / sizeof(unreadable[0]); i++) {
        ASSERT_EQ(cbm_setenv(name, unreadable[i], 1), 0);
        long out = 1234; /* a value the helper must not touch */
        ASSERT_TRUE(!cbm_env_long(name, &out));
        ASSERT_EQ(out, 1234);
    }

    ASSERT_EQ(cbm_unsetenv(name), 0);
    long out = 555;
    ASSERT_TRUE(!cbm_env_long(name, &out));
    ASSERT_EQ(out, 555);

    ASSERT_EQ(cbm_setenv(name, "5", 1), 0);
    ASSERT_TRUE(!cbm_env_long(name, NULL));

    if (saved) {
        (void)cbm_setenv(name, saved, 1);
        free(saved);
    } else {
        (void)cbm_unsetenv(name);
    }
    PASS();
}

/* ── compat_regex: compile-size guard (#127) ───────────────────── */

static uint64_t regex_units_ere(const char *pattern) {
    return cbm_regcomp_estimate_units(pattern, CBM_REG_EXTENDED);
}

static uint64_t regex_units_bre(const char *pattern) {
    return cbm_regcomp_estimate_units(pattern, 0);
}

/* Writes "(a|b|c|...)" with `branches` one-letter alternatives into buf, which
 * must hold 2 * branches + 2 bytes. */
static void regex_one_letter_alternation(char *buf, int branches) {
    char *w = buf;
    *w++ = '(';
    for (int i = 0; i < branches; i++) {
        if (i) {
            *w++ = '|';
        }
        *w++ = (char)('a' + i % 26);
    }
    *w++ = ')';
    *w = '\0';
}

TEST(regex_compile_refuses_oversized_expansion) {
    cbm_regex_t re;
    /* 14^4 = 38,416 expanded atoms from 25 bytes: over the 32,768-unit budget. */
    const char *nested = "((((a){14}){14}){14}){14}";
    ASSERT_EQ(cbm_regcomp(&re, nested, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_ETOOBIG);
    ASSERT_EQ(cbm_regcomp(&re, nested, CBM_REG_EXTENDED), CBM_REG_ETOOBIG);
    ASSERT_EQ(cbm_regcomp(&re, nested, CBM_REG_EXTENDED | CBM_REG_NOSUB | CBM_REG_ICASE),
              CBM_REG_ETOOBIG);
    /* Repeated alternation multiplies too: (16 + 16*16/8) x 255 x 3 = 36,720. */
    ASSERT_EQ(cbm_regcomp(&re, "((a|b|c|d|e|f|g|h|i|j|k|l|m|n|o|p){255}){3}",
                          CBM_REG_EXTENDED | CBM_REG_NOSUB),
              CBM_REG_ETOOBIG);
    /* Exact boundary: 509 branches = 32,894 refused; 508 = 32,766 accepted. */
    char alts[2 * 509 + 2];
    regex_one_letter_alternation(alts, 509);
    ASSERT_EQ(regex_units_ere(alts), 32894);
    ASSERT_EQ(cbm_regcomp(&re, alts, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_ETOOBIG);
    regex_one_letter_alternation(alts, 508);
    ASSERT_EQ(regex_units_ere(alts), 32766);
    ASSERT_LTE(regex_units_ere(alts), (uint64_t)CBM_REGEX_COMPILE_BUDGET_UNITS);
    /* Saturating overflow instead of wrapping around. */
    ASSERT_EQ(cbm_regcomp(&re, "(a{99999999999999999999}){99999999999999999999}",
                          CBM_REG_EXTENDED | CBM_REG_NOSUB),
              CBM_REG_ETOOBIG);
    /* Deep group nesting beyond the tracked limit is refused. */
    char deep[2 * 70 + 2];
    memset(deep, '(', 70);
    deep[70] = 'a';
    memset(deep + 71, ')', 70);
    deep[141] = '\0';
    ASSERT_EQ(cbm_regcomp(&re, deep, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_ETOOBIG);
    PASS();
}

TEST(regex_compile_accepts_expansion_under_budget) {
    cbm_regex_t re;
    ASSERT_EQ(regex_units_ere("((((a){13}){13}){13}){13}"), 28561);
    ASSERT_EQ(cbm_regcomp(&re, "((((a){13}){13}){13}){13}", CBM_REG_EXTENDED | CBM_REG_NOSUB),
              CBM_REG_OK);
    char *subject = malloc(28561 + 1);
    ASSERT_NOT_NULL(subject);
    memset(subject, 'a', 28561);
    subject[28561] = '\0';
    ASSERT_EQ(cbm_regexec(&re, subject, 0, NULL, 0), CBM_REG_OK);
    subject[28560] = '\0';
    ASSERT_EQ(cbm_regexec(&re, subject, 0, NULL, 0), CBM_REG_NOMATCH);
    free(subject);
    cbm_regfree(&re);
    PASS();
}

TEST(regex_compile_refuses_overlong_pattern) {
    cbm_regex_t re;
    char *pattern = malloc(CBM_REGEX_PATTERN_MAX_BYTES + 2);
    ASSERT_NOT_NULL(pattern);
    memset(pattern, 'a', CBM_REGEX_PATTERN_MAX_BYTES + 1);
    pattern[CBM_REGEX_PATTERN_MAX_BYTES + 1] = '\0';
    ASSERT_EQ(cbm_regcomp(&re, pattern, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_ETOOBIG);
    pattern[CBM_REGEX_PATTERN_MAX_BYTES] = '\0';
    ASSERT_EQ(cbm_regcomp(&re, pattern, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_OK);
    cbm_regfree(&re);
    free(pattern);
    PASS();
}

TEST(regex_compile_accepts_ordinary_intervals) {
    static const char *const patterns[] = {
        "[a-z]{1,64}",
        ".{0,255}",
        "(\\w{1,100}){1,20}",
        "(foo|bar|baz){2,5}",
        "^[A-Za-z_][A-Za-z0-9_]{0,255}$",
        "[0-9]{4}-[0-9]{2}-[0-9]{2}",
        "Depends\\(([A-Za-z_][A-Za-z0-9_.]*)",
        "^(ENV|ARG)[[:space:]]+([A-Za-z0-9_]+)[= ](.*)",
        "(default|value)[[:space:]]*=[[:space:]]*\"(https?://[^\"]+)\"",
        "(export[[:space:]]+)?([A-Za-z0-9_]+)=[\"']?(https?://[^ \t\"']+)",
        ".*Order.*",
        "^src/",
        "^no_such_dir/",
        "/api/.*",
        "^design/",
    };
    cbm_regex_t re;
    for (size_t i = 0; i < sizeof(patterns) / sizeof(patterns[0]); i++) {
        int rc = cbm_regcomp(&re, patterns[i], CBM_REG_EXTENDED | CBM_REG_NOSUB);
        ASSERT_EQ(rc, CBM_REG_OK);
        cbm_regfree(&re);
    }

    static const char *const prefixes[] = {"parse", "emit", "visit", "bind", "scan"};
    char names[CBM_SZ_4K];
    char *w = names;
    *w++ = '(';
    for (int i = 0; i < 400; i++) {
        w += snprintf(w, (size_t)(names + sizeof(names) - w), "%s%s_%03d", i ? "|" : "",
                      prefixes[i % 5], i);
    }
    *w++ = ')';
    *w = '\0';
    ASSERT_LTE(strlen(names), (size_t)CBM_REGEX_PATTERN_MAX_BYTES);
    ASSERT_GTE(regex_units_ere(names), (uint64_t)20000);
    ASSERT_LTE(regex_units_ere(names), (uint64_t)CBM_REGEX_COMPILE_BUDGET_UNITS);
    ASSERT_EQ(cbm_regcomp(&re, names, CBM_REG_EXTENDED | CBM_REG_NOSUB | CBM_REG_ICASE),
              CBM_REG_OK);
    ASSERT_EQ(cbm_regexec(&re, "Bind_123", 0, NULL, 0), CBM_REG_OK);
    ASSERT_EQ(cbm_regexec(&re, "bind_400", 0, NULL, 0), CBM_REG_NOMATCH);
    cbm_regfree(&re);

    static const char *const long_prefixes[] = {"compute_checksum", "validate_request",
                                                "serialize_record", "normalize_header",
                                                "dispatch_message"};
    const size_t long_cap = 400 * 21 + 3;
    char *long_names = malloc(long_cap);
    ASSERT_NOT_NULL(long_names);
    w = long_names;
    *w++ = '(';
    for (int i = 0; i < 400; i++) {
        w += snprintf(w, long_cap - (size_t)(w - long_names), "%s%s_%03d", i ? "|" : "",
                      long_prefixes[i % 5], i);
    }
    *w++ = ')';
    *w = '\0';
    ASSERT_EQ(strlen(long_names), 8401);
    ASSERT_EQ(regex_units_ere(long_names), 28000);
    ASSERT_EQ(cbm_regcomp(&re, long_names, CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_OK);
    ASSERT_EQ(cbm_regexec(&re, "normalize_header_123", 0, NULL, 0), CBM_REG_OK);
    ASSERT_EQ(cbm_regexec(&re, "normalize_header_400", 0, NULL, 0), CBM_REG_NOMATCH);
    cbm_regfree(&re);
    free(long_names);

    ASSERT_LTE(regex_units_ere(".{0,500}"), (uint64_t)CBM_REGEX_COMPILE_BUDGET_UNITS);
#ifdef __linux__
    ASSERT_EQ(cbm_regcomp(&re, ".{0,500}", CBM_REG_EXTENDED | CBM_REG_NOSUB), CBM_REG_OK);
    cbm_regfree(&re);
#endif
    PASS();
}

TEST(regex_estimate_counts_brackets_and_escapes_literally) {
    ASSERT_EQ(regex_units_ere("[{]{2}"), 2);
    ASSERT_EQ(regex_units_ere("\\{"), 1);
    ASSERT_EQ(regex_units_ere("a\\{2\\}"), 4);
    ASSERT_EQ(regex_units_ere("[]a]{2}"), 2);
    ASSERT_EQ(regex_units_ere("[^]a]{3}"), 3);
    ASSERT_EQ(regex_units_ere("[[:alpha:]]{4}"), 4);
    ASSERT_EQ(regex_units_ere("[a-z{3}]"), 1);
    ASSERT_EQ(regex_units_ere("a{"), 2);
    ASSERT_EQ(regex_units_ere("a{2"), 3);
    ASSERT_EQ(regex_units_ere("a{x}"), 4);
    ASSERT_EQ(regex_units_ere("a{2}"), 2);
    ASSERT_EQ(regex_units_ere("a{2,}"), 2);
    ASSERT_EQ(regex_units_ere("a{,3}"), 3);
    ASSERT_EQ(regex_units_ere("a{2,5}"), 5);
    ASSERT_EQ(regex_units_ere("a*b+c?"), 3);
    ASSERT_EQ(regex_units_ere("a{3}{3}"), 9);
    ASSERT_EQ(regex_units_ere("(ab){3}"), 6);
    ASSERT_EQ(regex_units_ere("((ab){3}){4}"), 24);
    ASSERT_EQ(regex_units_ere("a|b|c|d"), 4 + 2);
    ASSERT_EQ(regex_units_ere("(a|b|c|d){10}"), 60);
    ASSERT_EQ(regex_units_bre("a{2}"), 4);
    ASSERT_EQ(regex_units_bre("a\\{2\\}"), 2);
    ASSERT_EQ(regex_units_bre("\\(ab\\)\\{3\\}"), 6);
    ASSERT_EQ(regex_units_bre("(ab){3}"), 7);
    PASS();
}

SUITE(platform) {
    RUN_TEST(platform_now_ns);
    RUN_TEST(platform_now_ms);
    RUN_TEST(platform_nprocs);
    RUN_TEST(platform_file_exists);
    RUN_TEST(platform_is_dir);
    RUN_TEST(platform_file_size);
    RUN_TEST(platform_mmap);
    RUN_TEST(platform_mmap_nonexistent);
    RUN_TEST(platform_default_workers_env_override);
    RUN_TEST(platform_default_workers_env_zero_is_one_worker);
    RUN_TEST(platform_default_workers_env_invalid);
    RUN_TEST(platform_default_workers_env_unset);
    RUN_TEST(platform_env_long_reads_a_clean_number);
    RUN_TEST(platform_env_long_refuses_what_it_cannot_read);
    RUN_TEST(regex_compile_refuses_oversized_expansion);
    RUN_TEST(regex_compile_accepts_expansion_under_budget);
    RUN_TEST(regex_compile_refuses_overlong_pattern);
    RUN_TEST(regex_compile_accepts_ordinary_intervals);
    RUN_TEST(regex_estimate_counts_brackets_and_escapes_literally);
#ifdef __linux__
    RUN_TEST(cgroup_v2_cpu_quota);
    RUN_TEST(cgroup_v2_cpu_quota_rounds_up);
    RUN_TEST(cgroup_v2_cpu_unlimited);
    RUN_TEST(cgroup_v1_cpu_quota);
    RUN_TEST(cgroup_v1_cpu_unlimited);
    RUN_TEST(cgroup_no_cpu_files);
    RUN_TEST(cgroup_v2_mem);
    RUN_TEST(cgroup_v2_mem_unlimited);
    RUN_TEST(cgroup_v1_mem);
    RUN_TEST(cgroup_v1_mem_unlimited_sentinel);
    RUN_TEST(cgroup_no_mem_files);
#endif
}
