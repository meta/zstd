/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */



/* *************************************
*  Includes
***************************************/
#if defined(__linux__) && !defined(__ANDROID__) && !defined(ZSTD_NO_PERF_COUNTERS)
#  if defined(__has_include)
#    if __has_include(<linux/perf_event.h>)
#      define BMK_TRY_LINUX_PERF 1
#    endif
#  else
#    define BMK_TRY_LINUX_PERF 1
#  endif
#endif

#ifdef BMK_TRY_LINUX_PERF
#  ifndef _GNU_SOURCE
#    define _GNU_SOURCE
#  endif
#  include <errno.h>
#  include <unistd.h>
#  include <sys/ioctl.h>
#  include <sys/syscall.h>
#  include <linux/perf_event.h>
#  if defined(__NR_perf_event_open)
#    define BMK_HAVE_LINUX_PERF 1
#  endif
#endif

#include <stdlib.h>      /* malloc, free */
#include <string.h>      /* memset */
#include <assert.h>      /* assert */

#include "timefn.h"        /* UTIL_time_t, UTIL_getTime */
#include "benchfn.h"


/* *************************************
*  Constants
***************************************/
#define TIMELOOP_MICROSEC     SEC_TO_MICRO      /* 1 second */
#define TIMELOOP_NANOSEC      (1*1000000000ULL) /* 1 second */

#define KB *(1 <<10)
#define MB *(1 <<20)
#define GB *(1U<<30)


/* *************************************
*  Debug errors
***************************************/
#if defined(DEBUG) && (DEBUG >= 1)
#  include <stdio.h>       /* fprintf */
#  define DISPLAY(...)       fprintf(stderr, __VA_ARGS__)
#  define DEBUGOUTPUT(...) { if (DEBUG) DISPLAY(__VA_ARGS__); }
#else
#  define DEBUGOUTPUT(...)
#endif


/* error without displaying */
#define RETURN_QUIET_ERROR(retValue, ...) {           \
    DEBUGOUTPUT("%s: %i: \n", __FILE__, __LINE__);    \
    DEBUGOUTPUT("Error : ");                          \
    DEBUGOUTPUT(__VA_ARGS__);                         \
    DEBUGOUTPUT(" \n");                               \
    return retValue;                                  \
}

/* Abort execution if a condition is not met */
#define CONTROL(c) { if (!(c)) { DEBUGOUTPUT("error: %s \n", #c); abort(); } }


/* *************************************
*  Hardware performance counters (Linux perf_event_open)
***************************************/
typedef struct BMK_perfState_s BMK_perfState_t;

#ifdef BMK_HAVE_LINUX_PERF

#define BMK_PERF_NUM_EVENTS 4

struct BMK_perfState_s {
    int fds[BMK_PERF_NUM_EVENTS];
};

static long bmk_perfEventOpen(struct perf_event_attr* attr)
{
    return syscall(__NR_perf_event_open, attr, (pid_t)0, -1, -1, 0UL);
}

static void bmk_perfState_close(BMK_perfState_t* ps)
{
    if (ps == NULL) return;
    {   int i;
        for (i = 0; i < BMK_PERF_NUM_EVENTS; i++) {
            if (ps->fds[i] >= 0) {
                close(ps->fds[i]);
                ps->fds[i] = -1;
            }
        }
    }
    free(ps);
}

static BMK_perfStatus_e bmk_perfState_open(BMK_perfState_t** outState)
{
    static const __u64 eventConfigs[BMK_PERF_NUM_EVENTS] = {
        PERF_COUNT_HW_CPU_CYCLES,
        PERF_COUNT_HW_INSTRUCTIONS,
        PERF_COUNT_HW_BRANCH_INSTRUCTIONS,
        PERF_COUNT_HW_BRANCH_MISSES
    };
    BMK_perfState_t* const ps = (BMK_perfState_t*)malloc(sizeof(*ps));
    int i;
    int openedCount = 0;
    int sawPermDenied = 0;
    int sawUnsupported = 0;

    *outState = NULL;
    if (ps == NULL) return BMK_perf_error;

    for (i = 0; i < BMK_PERF_NUM_EVENTS; i++) {
        struct perf_event_attr attr;
        long fd;
        memset(&attr, 0, sizeof(attr));
        attr.type = PERF_TYPE_HARDWARE;
        attr.size = (unsigned)sizeof(attr);
        attr.config = eventConfigs[i];
        attr.disabled = 1;
        attr.exclude_kernel = 1;
        attr.exclude_hv = 1;
        attr.read_format = PERF_FORMAT_TOTAL_TIME_ENABLED
                         | PERF_FORMAT_TOTAL_TIME_RUNNING;

        fd = bmk_perfEventOpen(&attr);
        if (fd >= 0) {
            ps->fds[i] = (int)fd;
            openedCount++;
        } else {
            int const err = errno;
            ps->fds[i] = -1;
            if (err == EACCES || err == EPERM) {
                sawPermDenied = 1;
            } else if (err == ENOENT || err == ENOSYS || err == ENODEV
#ifdef EOPNOTSUPP
                    || err == EOPNOTSUPP
#endif
#ifdef ENOTSUP
                    || err == ENOTSUP
#endif
                    ) {
                sawUnsupported = 1;
            }
        }
    }

    if (openedCount == 0) {
        free(ps);
        if (sawPermDenied) return BMK_perf_permissionDenied;
        if (sawUnsupported) return BMK_perf_unsupported;
        return BMK_perf_error;
    }

    *outState = ps;
    return BMK_perf_ok;
}

static void bmk_perf_start(BMK_perfState_t* ps)
{
    int i;
    if (ps == NULL) return;
    for (i = 0; i < BMK_PERF_NUM_EVENTS; i++) {
        if (ps->fds[i] >= 0) {
            (void)ioctl(ps->fds[i], PERF_EVENT_IOC_RESET, 0);
            (void)ioctl(ps->fds[i], PERF_EVENT_IOC_ENABLE, 0);
        }
    }
}

static BMK_perfCounters_t bmk_perf_stop(BMK_perfState_t* ps, unsigned nbLoops)
{
    static const unsigned eventMasks[BMK_PERF_NUM_EVENTS] = {
        BMK_PERF_CYCLES,
        BMK_PERF_INSTRUCTIONS,
        BMK_PERF_BRANCHES,
        BMK_PERF_BRANCH_MISSES
    };
    BMK_perfCounters_t res;
    double values[BMK_PERF_NUM_EVENTS];
    int i;

    memset(&res, 0, sizeof(res));
    memset(values, 0, sizeof(values));
    if (ps == NULL) return res;

    /* Stop all counters first to keep the measured window tight */
    for (i = 0; i < BMK_PERF_NUM_EVENTS; i++) {
        if (ps->fds[i] >= 0) {
            (void)ioctl(ps->fds[i], PERF_EVENT_IOC_DISABLE, 0);
        }
    }

    for (i = 0; i < BMK_PERF_NUM_EVENTS; i++) {
        __u64 raw[3]; /* [0]: value, [1]: time_enabled, [2]: time_running */
        ssize_t n;
        if (ps->fds[i] < 0) continue;
        n = read(ps->fds[i], raw, sizeof(raw));
        if (n == (ssize_t)sizeof(raw) && raw[2] > 0) {
            double scaled = (double)raw[0];
            if (raw[2] < raw[1]) {
                scaled = scaled * ((double)raw[1] / (double)raw[2]);
            }
            values[i] = scaled / (double)nbLoops;
            res.availableMask |= eventMasks[i];
        }
    }

    res.cyclesPerRun = values[0];
    res.instructionsPerRun = values[1];
    res.branchesPerRun = values[2];
    res.branchMissesPerRun = values[3];
    return res;
}

#else

struct BMK_perfState_s {
    int unused;
};

static void bmk_perfState_close(BMK_perfState_t* ps)
{
    (void)ps;
}

static BMK_perfStatus_e bmk_perfState_open(BMK_perfState_t** outState)
{
    *outState = NULL;
    return BMK_perf_unsupported;
}

static void bmk_perf_start(BMK_perfState_t* ps)
{
    (void)ps;
}

static BMK_perfCounters_t bmk_perf_stop(BMK_perfState_t* ps, unsigned nbLoops)
{
    BMK_perfCounters_t res;
    (void)ps;
    (void)nbLoops;
    memset(&res, 0, sizeof(res));
    return res;
}

#endif /* BMK_HAVE_LINUX_PERF */


/* *************************************
*  Benchmarking an arbitrary function
***************************************/

int BMK_isSuccessful_runOutcome(BMK_runOutcome_t outcome)
{
    return outcome.error_tag_never_ever_use_directly == 0;
}

/* warning : this function will stop program execution if outcome is invalid !
 *           check outcome validity first, using BMK_isSuccessful_runOutcome() */
BMK_runTime_t BMK_extract_runTime(BMK_runOutcome_t outcome)
{
    CONTROL(outcome.error_tag_never_ever_use_directly == 0);
    return outcome.internal_never_ever_use_directly;
}

size_t BMK_extract_errorResult(BMK_runOutcome_t outcome)
{
    CONTROL(outcome.error_tag_never_ever_use_directly != 0);
    return outcome.error_result_never_ever_use_directly;
}

static BMK_runOutcome_t BMK_runOutcome_error(size_t errorResult)
{
    BMK_runOutcome_t b;
    memset(&b, 0, sizeof(b));
    b.error_tag_never_ever_use_directly = 1;
    b.error_result_never_ever_use_directly = errorResult;
    return b;
}

static BMK_runOutcome_t BMK_setValid_runTime(BMK_runTime_t runTime)
{
    BMK_runOutcome_t outcome;
    outcome.error_tag_never_ever_use_directly = 0;
    outcome.internal_never_ever_use_directly = runTime;
    return outcome;
}


/* initFn will be measured once, benchFn will be measured `nbLoops` times */
/* initFn is optional, provide NULL if none */
/* benchFn must return a size_t value that errorFn can interpret */
/* takes # of blocks and list of size & stuff for each. */
/* can report result of benchFn for each block into blockResult. */
/* blockResult is optional, provide NULL if this information is not required */
/* note : time per loop can be reported as zero if run time < timer resolution */
static BMK_runOutcome_t BMK_benchFunction_internal(BMK_benchParams_t p,
                                                   unsigned nbLoops,
                                                   BMK_perfState_t* perfState)
{
    nbLoops += !nbLoops;   /* minimum nbLoops is 1 */

    /* init */
    {   size_t i;
        for(i = 0; i < p.blockCount; i++) {
            if (p.dstCapacities[i] > 0)   /* dstBuffers[i] may be NULL when dstCapacities[i] == 0 */
                memset(p.dstBuffers[i], 0xE5, p.dstCapacities[i]);  /* warm up and erase result buffer */
    }   }

    /* benchmark */
    {   size_t dstSize = 0;
        UTIL_time_t clockStart;
        unsigned loopNb, blockNb;
        bmk_perf_start(perfState);
        clockStart = UTIL_getTime();
        if (p.initFn != NULL) p.initFn(p.initPayload);
        for (loopNb = 0; loopNb < nbLoops; loopNb++) {
            for (blockNb = 0; blockNb < p.blockCount; blockNb++) {
                size_t const res = p.benchFn(p.srcBuffers[blockNb], p.srcSizes[blockNb],
                                   p.dstBuffers[blockNb], p.dstCapacities[blockNb],
                                   p.benchPayload);
                if (loopNb == 0) {
                    if (p.blockResults != NULL) p.blockResults[blockNb] = res;
                    if ((p.errorFn != NULL) && (p.errorFn(res))) {
                        (void)bmk_perf_stop(perfState, nbLoops);
                        RETURN_QUIET_ERROR(BMK_runOutcome_error(res),
                            "Function benchmark failed on block %u (of size %u) with error %i",
                            blockNb, (unsigned)p.srcSizes[blockNb], (int)res);
                    }
                    dstSize += res;
            }   }
        }  /* for (loopNb = 0; loopNb < nbLoops; loopNb++) */

        {   PTime const totalTime = UTIL_clockSpanNano(clockStart);
            BMK_perfCounters_t const counters = bmk_perf_stop(perfState, nbLoops);
            BMK_runTime_t rt;
            rt.nanoSecPerRun = (double)totalTime / nbLoops;
            rt.sumOfReturn = dstSize;
            rt.counters = counters;
            return BMK_setValid_runTime(rt);
    }   }
}

BMK_runOutcome_t BMK_benchFunction(BMK_benchParams_t p,
                                   unsigned nbLoops)
{
    return BMK_benchFunction_internal(p, nbLoops, NULL);
}


/* ====  Benchmarking any function, providing intermediate results  ==== */

struct BMK_timedFnState_s {
    PTime timeSpent_ns;
    PTime timeBudget_ns;
    PTime runBudget_ns;
    BMK_runTime_t fastestRun;
    unsigned nbLoops;
    UTIL_time_t coolTime;
    BMK_perfState_t* perfState;
};  /* typedef'd to BMK_timedFnState_t within bench.h */

BMK_timedFnState_t* BMK_createTimedFnState(unsigned total_ms, unsigned run_ms)
{
    BMK_timedFnState_t* const r = (BMK_timedFnState_t*)malloc(sizeof(*r));
    if (r == NULL) return NULL;   /* malloc() error */
    r->perfState = NULL;
    BMK_resetTimedFnState(r, total_ms, run_ms);
    return r;
}

void BMK_timedFnState_disablePerfCounters(BMK_timedFnState_t* timedFnState)
{
    if (timedFnState == NULL) return;
    bmk_perfState_close(timedFnState->perfState);
    timedFnState->perfState = NULL;
}

BMK_perfStatus_e BMK_timedFnState_enablePerfCounters(BMK_timedFnState_t* timedFnState)
{
    if (timedFnState == NULL) return BMK_perf_error;
    if (timedFnState->perfState != NULL) return BMK_perf_ok;
    return bmk_perfState_open(&timedFnState->perfState);
}

void BMK_freeTimedFnState(BMK_timedFnState_t* state)
{
    BMK_timedFnState_disablePerfCounters(state);
    free(state);
}

BMK_timedFnState_t*
BMK_initStatic_timedFnState(void* buffer, size_t size, unsigned total_ms, unsigned run_ms)
{
    typedef char check_size[ 2 * (sizeof(BMK_timedFnState_shell) >= sizeof(struct BMK_timedFnState_s)) - 1];  /* static assert : a compilation failure indicates that BMK_timedFnState_shell is not large enough */
    typedef struct { check_size c; BMK_timedFnState_t tfs; } tfs_align;  /* force tfs to be aligned at its next best position */
    size_t const tfs_alignment = offsetof(tfs_align, tfs); /* provides the minimal alignment restriction for BMK_timedFnState_t */
    BMK_timedFnState_t* const r = (BMK_timedFnState_t*)buffer;
    if (buffer == NULL) return NULL;
    if (size < sizeof(struct BMK_timedFnState_s)) return NULL;
    if ((size_t)buffer % tfs_alignment) return NULL;  /* buffer must be properly aligned */
    r->perfState = NULL;
    BMK_resetTimedFnState(r, total_ms, run_ms);
    return r;
}

void BMK_resetTimedFnState(BMK_timedFnState_t* timedFnState, unsigned total_ms, unsigned run_ms)
{
    if (!total_ms) total_ms = 1 ;
    if (!run_ms) run_ms = 1;
    if (run_ms > total_ms) run_ms = total_ms;
    timedFnState->timeSpent_ns = 0;
    timedFnState->timeBudget_ns = (PTime)total_ms * TIMELOOP_NANOSEC / 1000;
    timedFnState->runBudget_ns = (PTime)run_ms * TIMELOOP_NANOSEC / 1000;
    timedFnState->fastestRun.nanoSecPerRun = (double)TIMELOOP_NANOSEC * 2000000000;  /* hopefully large enough : must be larger than any potential measurement */
    timedFnState->fastestRun.sumOfReturn = (size_t)(-1LL);
    memset(&timedFnState->fastestRun.counters, 0, sizeof(timedFnState->fastestRun.counters));
    timedFnState->nbLoops = 1;
    timedFnState->coolTime = UTIL_getTime();
}

/* Tells if nb of seconds set in timedFnState for all runs is spent.
 * note : this function will return 1 if BMK_benchFunctionTimed() has actually errored. */
int BMK_isCompleted_TimedFn(const BMK_timedFnState_t* timedFnState)
{
    return (timedFnState->timeSpent_ns >= timedFnState->timeBudget_ns);
}


#undef MIN
#define MIN(a,b)   ( (a) < (b) ? (a) : (b) )

#define MINUSABLETIME  (TIMELOOP_NANOSEC / 2)  /* 0.5 seconds */

BMK_runOutcome_t BMK_benchTimedFn(BMK_timedFnState_t* cont,
                                  BMK_benchParams_t p)
{
    PTime const runBudget_ns = cont->runBudget_ns;
    PTime const runTimeMin_ns = runBudget_ns / 2;
    int completed = 0;
    BMK_runTime_t bestRunTime = cont->fastestRun;

    while (!completed) {
        BMK_runOutcome_t const runResult = BMK_benchFunction_internal(p, cont->nbLoops, cont->perfState);

        if(!BMK_isSuccessful_runOutcome(runResult)) { /* error : move out */
            return runResult;
        }

        {   BMK_runTime_t const newRunTime = BMK_extract_runTime(runResult);
            double const loopDuration_ns = newRunTime.nanoSecPerRun * cont->nbLoops;

            cont->timeSpent_ns += (unsigned long long)loopDuration_ns;

            /* estimate nbLoops for next run to last approximately 1 second */
            if (loopDuration_ns > ((double)runBudget_ns / 50)) {
                double const fastestRun_ns = MIN(bestRunTime.nanoSecPerRun, newRunTime.nanoSecPerRun);
                cont->nbLoops = (unsigned)((double)runBudget_ns / fastestRun_ns) + 1;
            } else {
                /* previous run was too short : blindly increase workload by x multiplier */
                const unsigned multiplier = 10;
                assert(cont->nbLoops < ((unsigned)-1) / multiplier);  /* avoid overflow */
                cont->nbLoops *= multiplier;
            }

            if(loopDuration_ns < (double)runTimeMin_ns) {
                /* don't report results for which benchmark run time was too small : increased risks of rounding errors */
                assert(completed == 0);
                continue;
            } else {
                if(newRunTime.nanoSecPerRun < bestRunTime.nanoSecPerRun) {
                    bestRunTime = newRunTime;
                }
                completed = 1;
            }
        }
    }   /* while (!completed) */

    return BMK_setValid_runTime(bestRunTime);
}
