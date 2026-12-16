/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* Deterministic tests of the `--adapt` level controller (programs/fileio_adapt.h) :
 * time and job progression are simulated, so no test depends on timing. */

#include <stdio.h>
#include <stdlib.h>
#include "fileio_adapt.h"

#define SEC 1000000ULL

static int g_failures = 0;

#define CHECK_EQ(actual, expected) do {                                         \
    int const a_ = (actual), e_ = (expected);                                   \
    if (a_ != e_) {                                                             \
        fprintf(stderr, "%s:%d: %s == %d, expected %d\n",                       \
                __FILE__, __LINE__, #actual, a_, e_);                           \
        g_failures++;                                                           \
    }                                                                           \
} while (0)

/* simulates `seconds` of main thread activity, waiting for compression during `waitPercent` of the time,
 * while job `jobID` is created, then asks the controller for a level */
static int step(FIO_adaptCtx* ctx, unsigned seconds, unsigned waitPercent, unsigned jobID)
{
    unsigned long long const window = seconds * SEC;
    FIO_adapt_record(ctx, FIO_adapt_wait, window * waitPercent / 100);
    FIO_adapt_record(ctx, FIO_adapt_read, window * (100 - waitPercent) / 100);
    return FIO_adapt_update(ctx, window, jobID);
}

static void test_warmUp(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 3, -50, 22, 4);
    /* jobs 1..5 fill the 4 workers : not measured, even if input never waits */
    CHECK_EQ(step(&ctx, 2, 0, 1), 3);
    CHECK_EQ(step(&ctx, 2, 0, 5), 3);
    CHECK_EQ(ctx.decided, 0);
    /* job 6 : input bound, but going up needs a window covering 4 new jobs */
    CHECK_EQ(step(&ctx, 2, 0, 6), 3);
    CHECK_EQ(ctx.decided, 0);
    /* job 9 : 4 new jobs since job 5 => stronger */
    CHECK_EQ(step(&ctx, 2, 0, 9), 4);
    CHECK_EQ(ctx.decided, 1);
}

static void test_noNewJob(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 10, -50, 22, 2);
    CHECK_EQ(step(&ctx, 2, 0, 4), 11);
    /* no new job : a new level couldn't be applied, so no decision, whatever the measure */
    CHECK_EQ(step(&ctx, 5, 100, 4), 11);
    CHECK_EQ(ctx.decided, 0);
}

static void test_settleAfterChange(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 10, -50, 22, 2);
    CHECK_EQ(step(&ctx, 2, 0, 4), 11);     /* change at job 4 */
    /* jobs 5..7 : workers still hold jobs at the previous level */
    CHECK_EQ(step(&ctx, 2, 100, 5), 11);
    CHECK_EQ(step(&ctx, 2, 100, 7), 11);
    CHECK_EQ(ctx.decided, 0);
    /* job 9 : measured since job 7, 2 new jobs for 2 workers */
    CHECK_EQ(step(&ctx, 2, 0, 9), 12);
}

static void test_minimumWindow(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 10, -50, 22, 1);
    /* fast jobs : wait for a 1 s window before deciding */
    FIO_adapt_record(&ctx, FIO_adapt_wait, SEC / 2);
    CHECK_EQ(FIO_adapt_update(&ctx, SEC / 2, 3), 10);
    CHECK_EQ(ctx.decided, 0);
    FIO_adapt_record(&ctx, FIO_adapt_wait, SEC / 2);
    CHECK_EQ(FIO_adapt_update(&ctx, SEC / 2, 4), 6);   /* waited 100% of 1 s */
    CHECK_EQ(ctx.decided, 1);
}

static void test_asymmetricWindow(void)
{
    FIO_adaptCtx ctx;
    /* 4 workers : waiting in a short window is enough to go down */
    FIO_adapt_init(&ctx, 15, -50, 22, 4);
    CHECK_EQ(step(&ctx, 2, 0, 5), 15);     /* warm up */
    CHECK_EQ(step(&ctx, 2, 40, 6), 14);
    /* but no waiting must be observed over 4 new jobs to go up : the window keeps growing until then */
    FIO_adapt_init(&ctx, 15, -50, 22, 4);
    CHECK_EQ(step(&ctx, 2, 0, 5), 15);
    CHECK_EQ(step(&ctx, 2, 0, 6), 15);
    CHECK_EQ(step(&ctx, 2, 0, 8), 15);
    CHECK_EQ(step(&ctx, 2, 100, 9), 14);   /* waiting appears : 2 s of the 6 s window => faster */
}

static void test_failedLevelHold(void)
{
    FIO_adaptCtx ctx;
    unsigned job = 2;
    int i, attempts;
    FIO_adapt_init(&ctx, 10, -50, 22, 1);
    CHECK_EQ(step(&ctx, 2, 0, ++job), 11);
    job += 2;
    CHECK_EQ(step(&ctx, 2, 30, ++job), 10);   /* 11 is too slow */
    /* 11 can't be reached again for 4 attempts, then can */
    for (attempts = 1; ; attempts++) {
        job += 2;
        if (step(&ctx, 2, 0, ++job) == 11 || attempts > 50) break;
    }
    CHECK_EQ(attempts, 5);
    /* 11 fails again : twice longer */
    job += 2;
    CHECK_EQ(step(&ctx, 2, 30, ++job), 10);
    for (attempts = 1; ; attempts++) {
        job += 2;
        if (step(&ctx, 2, 0, ++job) == 11 || attempts > 50) break;
    }
    CHECK_EQ(attempts, 9);
    /* repeated failures : capped */
    for (i = 0; i < 6; i++) {
        job += 2;
        step(&ctx, 2, 30, ++job);
        for (attempts = 1; ; attempts++) {
            job += 2;
            if (step(&ctx, 2, 0, ++job) == 11 || attempts > 50) break;
        }
    }
    CHECK_EQ(attempts, FIO_ADAPT_HOLD_MAX + 1);
    /* the ceiling follows the latest failure : 12 fails, then 11 fails, 11 is held */
    FIO_adapt_init(&ctx, 12, -50, 22, 1);
    CHECK_EQ(step(&ctx, 2, 30, 3), 11);
    CHECK_EQ(step(&ctx, 2, 30, 6), 10);       /* ceiling 11 */
    CHECK_EQ(step(&ctx, 2, 0, 9), 10);        /* held : would reach 11 */
}

static void test_band(void)
{
    /* waiting share => level change, starting from level 15 */
    static const struct { unsigned waitPercent; int expected; } cases[] = {
        {  0, 16 },   /* input or output bound : stronger */
        {  4, 15 },   /* within band : stay */
        { 12, 15 },
        { 13, 14 },   /* compression bound : faster */
        { 50, 14 },
        { 51, 13 },   /* waiting most of the time : several levels */
        { 76, 12 },
        { 88, 11 },
        {100, 11 },
    };
    size_t n;
    for (n = 0; n < sizeof(cases) / sizeof(cases[0]); n++) {
        FIO_adaptCtx ctx;
        FIO_adapt_init(&ctx, 15, -50, 22, 1);
        if (step(&ctx, 8, cases[n].waitPercent, 3) != cases[n].expected) {
            fprintf(stderr, "band : wait %u%% => level %d, expected %d\n",
                    cases[n].waitPercent, ctx.level, cases[n].expected);
            g_failures++;
        }
    }
}

static void test_bounds(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 21, 3, 22, 1);
    CHECK_EQ(step(&ctx, 2, 0, 3), 22);
    /* at max, level doesn't change, and doesn't restart settling : next job is measured */
    CHECK_EQ(step(&ctx, 2, 0, 6), 22);
    CHECK_EQ(ctx.settleUntilJobID, 5u);
    CHECK_EQ(step(&ctx, 2, 100, 7), 18);
    CHECK_EQ(step(&ctx, 2, 100, 10), 14);
    FIO_adapt_init(&ctx, 5, 3, 22, 1);
    CHECK_EQ(step(&ctx, 2, 100, 3), 3);    /* min */
}

static void test_skipLevelZero(void)
{
    FIO_adaptCtx ctx;
    FIO_adapt_init(&ctx, 1, -5, 22, 1);
    CHECK_EQ(step(&ctx, 2, 20, 3), -1);    /* 1 - 1 = 0 means "default level" : skip it */
    FIO_adapt_init(&ctx, -1, -5, 22, 1);
    CHECK_EQ(step(&ctx, 2, 0, 3), 1);      /* -1 + 1 = 0 : skip it */
}

/* low entropy data, then hard data, with 4 workers : the level climbs, then comes back down */
static void test_scenario(void)
{
    FIO_adaptCtx ctx;
    unsigned job = 0;
    int i;
    FIO_adapt_init(&ctx, 3, -50, 22, 4);
    for (i = 0; i < 200; i++) step(&ctx, 1, 0, ++job);       /* input bound */
    CHECK_EQ(ctx.level, 22);
    for (i = 0; i < 20; i++) step(&ctx, 10, 95, ++job);      /* compression bound */
    CHECK_EQ(ctx.level < 10, 1);
}

int main(void)
{
    test_warmUp();
    test_noNewJob();
    test_settleAfterChange();
    test_minimumWindow();
    test_asymmetricWindow();
    test_failedLevelHold();
    test_band();
    test_bounds();
    test_skipLevelZero();
    test_scenario();
    if (g_failures) {
        fprintf(stderr, "adaptTests : %d failures \n", g_failures);
        return 1;
    }
    printf("adaptTests : all tests passed \n");
    return 0;
}
