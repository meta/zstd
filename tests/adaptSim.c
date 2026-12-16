/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* adaptSim : simulation tests of the `--adapt` level controller (programs/fileio_adapt.h)
 *
 * A deterministic model of `zstd --adapt` drives the real controller :
 * - the main thread reads 128 KB chunks from an input limited in rate, feeds them to the multi-threaded compressor,
 *   and writes compressed output to an output limited in rate. Its time is recorded as read, wait or write,
 *   as programs/fileio.c does.
 * - ZSTDMT : input is cut into jobs. A full job is prepared with the current level, then waits for a free worker ;
 *   while it waits, no input can be ingested. Workers publish output every 512 KB of input. Output is flushed
 *   in job order, and a job slot is released once its output is fully flushed.
 *   A call which can't ingest input waits until the oldest job publishes more output.
 * - CPU : each level has a speed and a ratio, for hard and for easy (low entropy) data.
 *   Workers share the available cores.
 * - Conditions change over time : input rate, output rate and nb of cores by time, compressibility by stream position.
 *
 * The previous controller of programs/fileio.c is modeled too ("legacy"), to check that the simulation
 * reproduces issue #2200, and to compare.
 *
 * Usage : adaptSim [-v|-vv] [testName]
 *   -v : print a summary of each simulation, -vv : also each decision of the controller
 *   testName : run only this test
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "fileio_adapt.h"

/*-*************************************
*  Model constants
***************************************/
#define MB (1024.0 * 1024.0)
#define IN_CHUNK (128.0 * 1024)       /* ZSTD_CStreamInSize() : bytes per fread() */
#define JOB_CHUNK (512.0 * 1024)      /* workers publish output every 4 * ZSTD_BLOCKSIZE_MAX of input */
#define DT 0.002                      /* simulation step (s) */
#define ADAPT_PERIOD (1.0 / 6)        /* REFRESH_RATE : period of level checks (s) */
#define SIM_TIME_MAX 3000.0           /* abort a simulation which doesn't complete */
#define LEVEL_LOWEST -5
#define LEVEL_HIGHEST 22
#define MAX_JOBS 64
#define MAX_TRACE 4096
#define MAX_PHASES 8
#define MAX_SEGMENTS 32

typedef enum { data_hard = 0, data_easy = 1 } dataKind_e;

/* single thread speed (MB/s) and ratio of levels 1-22 on "hard" data : typical files */
static const double g_speed[23] = { 0, 470, 360, 280, 260, 150, 120, 95, 80, 65, 50, 40, 33, 18, 15, 12, 8, 6.5, 5, 3.5, 2.8, 2.2, 1.8 };
static const double g_ratio[23] = { 0, 2.88, 3.03, 3.13, 3.17, 3.31, 3.38, 3.44, 3.48, 3.52, 3.56, 3.58, 3.60, 3.65, 3.67, 3.70, 3.80, 3.87, 3.92, 3.99, 4.04, 4.09, 4.14 };

static double levelSpeed(int level, dataKind_e kind)
{
    double const s = (level >= 1) ? g_speed[level] : g_speed[1] + 110.0 * (1 - level);
    return (kind == data_easy ? 15 * s : s) * MB;
}

static double levelRatio(int level, dataKind_e kind)
{
    double const r = (level >= 1) ? g_ratio[level] : g_ratio[1] - 0.08 * (1 - level);
    return kind == data_easy ? 60 * r : r;
}

/*-*************************************
*  Scenarios
***************************************/
typedef struct {
    double at;        /* conditions apply from this time (s) */
    double inRate;    /* MB/s, 0 = unlimited */
    double outRate;   /* MB/s, 0 = unlimited */
    double cores;     /* cores available for compression, 0 = unlimited */
} phase_t;

typedef struct {
    double size;      /* MB of input */
    dataKind_e kind;
} segment_t;

typedef struct {
    const char* name;
    int nbWorkers;
    double jobSize;   /* MB */
    int startLevel, minLevel, maxLevel;
    int nbSegments;
    segment_t segments[MAX_SEGMENTS];
    int nbPhases;
    phase_t phases[MAX_PHASES];
} scenario_t;

typedef enum { ctrl_new, ctrl_legacy, ctrl_fixed } controller_e;

static int g_verbose = 0;   /* 1 : summary of each simulation, 2 : also each decision of the controller */

typedef struct {
    double time;              /* wall time (s) */
    double inBytes, outBytes;
    int nbTrace;
    double traceTime[MAX_TRACE];
    int traceLevel[MAX_TRACE];
    int lowest, highest;      /* levels reached */
    int completed;
} result_t;

static double throughput(const result_t* r) { return r->inBytes / MB / r->time; }

/* level in use at time t */
static int levelAt(const result_t* r, double t)
{
    int i, level = r->traceLevel[0];
    for (i = 0; i < r->nbTrace && r->traceTime[i] <= t; i++) level = r->traceLevel[i];
    return level;
}

/* first time >= t0 when the level is <= target (below=1) or >= target (below=0), or -1 */
static double firstTimeReaching(const result_t* r, double t0, int target, int below)
{
    int i;
    if (below ? levelAt(r, t0) <= target : levelAt(r, t0) >= target) return t0;
    for (i = 0; i < r->nbTrace; i++) {
        if (r->traceTime[i] < t0) continue;
        if (below ? r->traceLevel[i] <= target : r->traceLevel[i] >= target) return r->traceTime[i];
    }
    return -1;
}

/* time-weighted mean level over [t0, t1] */
static double meanLevel(const result_t* r, double t0, double t1)
{
    double sum = 0, t;
    for (t = t0; t < t1; t += 0.05) sum += levelAt(r, t) * 0.05;
    return sum / (t1 - t0);
}

/*-*************************************
*  Simulation
***************************************/
typedef enum { job_filling, job_ready, job_running, job_done } jobState_e;

typedef struct {
    jobState_e state;
    int level;
    double start;           /* stream position of the job's first byte */
    double size;            /* bytes ingested so far, then job size */
    double consumed;        /* bytes compressed */
    double produced;        /* compressed bytes generated */
    double published;       /* compressed bytes visible to the main thread (at chunk boundaries) */
    double flushed;         /* compressed bytes taken by the main thread */
} job_t;

typedef struct {
    const scenario_t* sc;
    controller_e ctrl;
    double total;           /* input size (bytes) */
    double t;
    int level;              /* level for next jobs */
    /* input */
    double streamPos;       /* bytes read from input */
    double readProgress;    /* bytes of the chunk being read */
    double staged;          /* bytes read, not yet ingested */
    /* output */
    double pendingWrite;    /* bytes taken from the compressor, not yet written */
    double outBytes;
    /* ZSTDMT */
    job_t jobs[MAX_JOBS];   /* jobs[first .. first+nbJobs-1] : oldest first */
    int first, nbJobs;
    int tableSize;          /* jobs table : nbWorkers+2, rounded up to a power of 2 */
    unsigned posted;        /* ZSTD_frameProgression.currentJobID */
    double retiredProduced; /* totals of released jobs */
    double retiredConsumed;
    int blockedCall;        /* main thread is inside a call waiting for output */
    /* new controller */
    FIO_adaptCtx adapt;
    /* legacy controller */
    unsigned inputPresented, inputBlocked, flushWaiting, lastJobID;
    double prevConsumed, prevProduced, prevFlushed;                 /* previous_zfp_update */
    double corrIngested, corrConsumed, corrProduced, corrFlushed;   /* previous_zfp_correction */
    int speedChange;        /* 0 : none, 1 : slower (level up), -1 : faster (level down) */
    double nextAdapt;
    result_t* res;
} sim_t;

static const phase_t* currentPhase(const sim_t* s)
{
    int i, p = 0;
    for (i = 0; i < s->sc->nbPhases; i++) if (s->sc->phases[i].at <= s->t) p = i;
    return &s->sc->phases[p];
}

static dataKind_e kindAt(const scenario_t* sc, double pos)
{
    int i;
    double end = 0;
    for (i = 0; i < sc->nbSegments; i++) {
        end += sc->segments[i].size * MB;
        if (pos < end) return sc->segments[i].kind;
    }
    return sc->segments[sc->nbSegments - 1].kind;
}

static job_t* jobAt(sim_t* s, int n) { return &s->jobs[(s->first + n) % MAX_JOBS]; }
static job_t* lastJob(sim_t* s) { return s->nbJobs ? jobAt(s, s->nbJobs - 1) : NULL; }

static void traceLevel(sim_t* s)
{
    result_t* const r = s->res;
    if (r->nbTrace && r->traceLevel[r->nbTrace - 1] == s->level) return;
    if (r->nbTrace < MAX_TRACE) {
        r->traceTime[r->nbTrace] = s->t;
        r->traceLevel[r->nbTrace] = s->level;
        r->nbTrace++;
    }
    if (s->level < r->lowest) r->lowest = s->level;
    if (s->level > r->highest) r->highest = s->level;
}

static int nbRunning(sim_t* s)
{
    int n, c = 0;
    for (n = 0; n < s->nbJobs; n++) c += (jobAt(s, n)->state == job_running);
    return c;
}

/* a ready job starts as soon as a worker is free */
static void postReadyJob(sim_t* s)
{
    job_t* const j = lastJob(s);
    if (j && j->state == job_ready && nbRunning(s) < s->sc->nbWorkers) {
        j->state = job_running;
        s->posted++;
    }
}

static void workersStep(sim_t* s)
{
    const phase_t* const ph = currentPhase(s);
    int const running = nbRunning(s);
    double const share = (ph->cores > 0 && running > ph->cores) ? ph->cores / running : 1.0;
    int n;
    for (n = 0; n < s->nbJobs; n++) {
        job_t* const j = jobAt(s, n);
        double budget = DT * share;   /* seconds of compression */
        while (j->state == job_running && budget > 1e-12) {
            /* compress up to the next chunk boundary, at the speed of the data there */
            double const pos = j->start + j->consumed;
            dataKind_e const kind = kindAt(s->sc, pos);
            double const speed = levelSpeed(j->level, kind);
            double const chunkEnd = (double)((long long)(j->consumed / JOB_CHUNK) + 1) * JOB_CHUNK;
            double const target = chunkEnd < j->size ? chunkEnd : j->size;
            double const step = (target - j->consumed) < speed * budget ? (target - j->consumed) : speed * budget;
            j->consumed += step;
            j->produced += step / levelRatio(j->level, kind);
            budget -= step / speed;
            if (j->consumed >= target - 1e-6) {
                j->consumed = target;
                j->published = j->produced;
                if (j->consumed >= j->size) j->state = job_done;
            }
        }
    }
    postReadyJob(s);
}

/* takes published output of the oldest job, as ZSTDMT_flushProduced() ; @return : bytes taken */
static double fetchOutput(sim_t* s)
{
    double taken = 0;
    while (s->nbJobs) {
        job_t* const j = jobAt(s, 0);
        double const avail = j->published - j->flushed;
        if (j->state == job_filling || j->state == job_ready) break;
        taken += avail;
        j->flushed = j->published;
        if (j->state == job_done && j->flushed >= j->produced) {
            s->retiredProduced += j->produced;
            s->retiredConsumed += j->consumed;
            s->first = (s->first + 1) % MAX_JOBS;
            s->nbJobs--;
            continue;
        }
        break;
    }
    s->pendingWrite += taken;
    return taken;
}

/* output of the oldest job available before a call, as ZSTD_toFlushNow() */
static double toFlushNow(sim_t* s)
{
    job_t* j;
    if (!s->nbJobs) return 0;
    j = jobAt(s, 0);
    return (j->state == job_running || j->state == job_done) ? j->published - j->flushed : 0;
}

/* ingests staged input ; @return : bytes ingested */
static double ingest(sim_t* s)
{
    double const jobSize = s->sc->jobSize * MB;
    job_t* j = lastJob(s);
    double n;
    if (j && j->state == job_ready) return 0;   /* a prepared job waits for a worker : no input */
    if (!j || j->state != job_filling) {
        if (s->nbJobs >= s->tableSize) return 0;   /* jobs table full */
        j = &s->jobs[(s->first + s->nbJobs) % MAX_JOBS];
        memset(j, 0, sizeof(*j));
        j->state = job_filling;
        j->start = s->streamPos - s->staged;
        s->nbJobs++;
    }
    n = jobSize - j->size < s->staged ? jobSize - j->size : s->staged;
    j->size += n;
    s->staged -= n;
    if (j->size >= jobSize) {
        j->state = job_ready;
        j->level = s->level;   /* job parameters are copied when the job is prepared */
        postReadyJob(s);
    }
    return n;
}

/* last job of the stream : prepare it even if not full */
static void endOfInput(sim_t* s)
{
    job_t* const j = lastJob(s);
    if (j && j->state == job_filling && j->size > 0) {
        j->state = job_ready;
        j->level = s->level;
        postReadyJob(s);
    }
}

static void record(sim_t* s, FIO_adaptActivity_e activity, double seconds)
{
    FIO_adapt_record(&s->adapt, activity, (unsigned long long)(seconds * 1e6));
}

/* one call of ZSTD_compressStream2(), as seen by the main thread ; @return : 1 if the main thread must wait */
static int compressCall(sim_t* s)
{
    double fetched, ingested = 0;
    if (s->blockedCall) {
        /* the call waits until the oldest job publishes more output */
        if (fetchOutput(s) <= 0) return 1;
        s->blockedCall = 0;
        return 0;
    }
    s->inputPresented++;
    if (toFlushNow(s) <= 0) s->flushWaiting = 1;
    if (s->staged > 0) ingested = ingest(s);
    else if (s->streamPos >= s->total) endOfInput(s);
    fetched = fetchOutput(s);
    if (ingested <= 0) {
        s->inputBlocked++;
        if (fetched <= 0 && s->nbJobs) { s->blockedCall = 1; return 1; }
    }
    return 0;
}

/* the main thread loop of FIO_compressZstdFrame() : read a chunk, compress it (one or more calls), write output */
static void mainThreadStep(sim_t* s)
{
    const phase_t* const ph = currentPhase(s);
    double budget = DT;
    while (budget > 1e-12) {
        int const inputDone = s->streamPos >= s->total;
        if (s->pendingWrite > 0) {   /* write compressed output */
            if (ph->outRate <= 0) {
                s->outBytes += s->pendingWrite;
                s->pendingWrite = 0;
            } else {
                double const rate = ph->outRate * MB;
                double const w = s->pendingWrite < rate * budget ? s->pendingWrite : rate * budget;
                s->pendingWrite -= w;
                s->outBytes += w;
                budget -= w / rate;
                record(s, FIO_adapt_write, w / rate);
            }
        } else if (s->staged > 0 || s->blockedCall || (inputDone && s->nbJobs)) {   /* compress */
            if (compressCall(s)) {
                record(s, FIO_adapt_wait, budget);
                budget = 0;
            }
        } else if (!inputDone) {   /* read input */
            double const chunk = (s->total - s->streamPos) < IN_CHUNK ? (s->total - s->streamPos) : IN_CHUNK;
            if (ph->inRate <= 0) {
                s->readProgress = chunk;
            } else {
                double const rate = ph->inRate * MB;
                double const r = (chunk - s->readProgress) < rate * budget ? (chunk - s->readProgress) : rate * budget;
                s->readProgress += r;
                budget -= r / rate;
                record(s, FIO_adapt_read, r / rate);
            }
            if (s->readProgress >= chunk - 1e-6) {
                s->streamPos += chunk;
                s->staged += chunk;
                s->readProgress = 0;
            }
        } else {
            break;   /* everything written */
        }
    }
}

/* as ZSTDMT_getFrameProgression() */
static void progression(sim_t* s, double* ingested, double* consumed, double* produced, double* flushed, unsigned* nbActive)
{
    int n;
    *ingested = *consumed = s->retiredConsumed;
    *produced = *flushed = s->retiredProduced;
    *nbActive = 0;
    for (n = 0; n < s->nbJobs; n++) {
        job_t* const j = jobAt(s, n);
        *ingested += j->size;
        if (j->state == job_filling) continue;
        *consumed += j->consumed;
        *produced += j->published;
        *flushed += j->flushed;
        *nbActive += (j->consumed < j->size);
    }
}

static int clampLevel(const sim_t* s, int level, int direction)
{
    int const maxLevel = s->sc->maxLevel < LEVEL_HIGHEST ? s->sc->maxLevel : LEVEL_HIGHEST;
    if (level > maxLevel) level = maxLevel;
    if (level < s->sc->minLevel) level = s->sc->minLevel;
    if (level == 0) level = direction > 0 ? 1 : -1;   /* skip 0 */
    return level;
}

/* the controller of programs/fileio.c before this redesign */
static void legacyAdapt(sim_t* s)
{
    double ingested, consumed, produced, flushed;
    unsigned nbActive;
    progression(s, &ingested, &consumed, &produced, &flushed, &nbActive);

    if (s->posted > 1) {
        double const newlyProduced = produced - s->prevProduced;
        double const newlyFlushed = flushed - s->prevFlushed;
        if (consumed <= s->prevConsumed && nbActive == 0) s->speedChange = 1;   /* consumed never decreases */
        s->prevConsumed = consumed; s->prevProduced = produced; s->prevFlushed = flushed;
        if (newlyProduced > newlyFlushed * 9 / 8 && !s->flushWaiting) s->speedChange = 1;
        s->flushWaiting = 0;
    }
    if (s->posted > s->lastJobID) {
        if (s->posted > (unsigned)s->sc->nbWorkers + 1) {
            if (s->inputBlocked == 0) {
                s->speedChange = 1;
            } else if (s->speedChange == 0) {
                double const nIngested = ingested - s->corrIngested, nConsumed = consumed - s->corrConsumed;
                double const nProduced = produced - s->corrProduced, nFlushed = flushed - s->corrFlushed;
                s->corrIngested = ingested; s->corrConsumed = consumed; s->corrProduced = produced; s->corrFlushed = flushed;
                if (s->inputBlocked > s->inputPresented / 8
                  && nFlushed * 33 / 32 > nProduced
                  && nIngested * 33 / 32 > nConsumed)
                    s->speedChange = -1;
            }
            s->inputBlocked = 0;
            s->inputPresented = 0;
        }
        if (s->speedChange) s->level = clampLevel(s, s->level + s->speedChange, s->speedChange);
        s->speedChange = 0;
        s->lastJobID = s->posted;
    }
}

static void adaptStep(sim_t* s)
{
    if (s->ctrl == ctrl_new) {
        s->level = FIO_adapt_update(&s->adapt, (unsigned long long)(ADAPT_PERIOD * 1e6), s->posted);
        if (g_verbose >= 2 && s->adapt.decided)
            printf("    %6.1f s  job %4u  read %3.0f%% wait %3.0f%% write %3.0f%% of %4.1f s => level %d \n", s->t, s->posted,
                   100.0 * s->adapt.lastActivityMicro[FIO_adapt_read] / s->adapt.lastWindowMicro,
                   100.0 * s->adapt.lastActivityMicro[FIO_adapt_wait] / s->adapt.lastWindowMicro,
                   100.0 * s->adapt.lastActivityMicro[FIO_adapt_write] / s->adapt.lastWindowMicro,
                   s->adapt.lastWindowMicro / 1e6, s->level);
    } else if (s->ctrl == ctrl_legacy) {
        legacyAdapt(s);
    }
    traceLevel(s);
}

static void simulate(const scenario_t* sc, controller_e ctrl, int fixedLevel, result_t* res)
{
    sim_t* const s = (sim_t*)calloc(1, sizeof(sim_t));
    int i;
    if (s == NULL) { fprintf(stderr, "allocation failure \n"); exit(2); }
    memset(res, 0, sizeof(*res));
    s->sc = sc;
    s->ctrl = ctrl;
    s->res = res;
    for (i = 0; i < sc->nbSegments; i++) s->total += sc->segments[i].size * MB;
    s->level = (ctrl == ctrl_fixed) ? fixedLevel : sc->startLevel;
    for (s->tableSize = 1; s->tableSize < sc->nbWorkers + 2; s->tableSize *= 2) {}
    FIO_adapt_init(&s->adapt, sc->startLevel, sc->minLevel,
                   sc->maxLevel < LEVEL_HIGHEST ? sc->maxLevel : LEVEL_HIGHEST, (unsigned)sc->nbWorkers);
    s->nextAdapt = ADAPT_PERIOD;
    res->lowest = res->highest = s->level;
    traceLevel(s);
    while (s->t < SIM_TIME_MAX) {
        workersStep(s);
        mainThreadStep(s);
        s->t += DT;
        if (s->t >= s->nextAdapt) {
            adaptStep(s);
            s->nextAdapt += ADAPT_PERIOD;
        }
        if (s->streamPos >= s->total && s->staged <= 0 && s->nbJobs == 0 && s->pendingWrite <= 0) {
            res->completed = 1;
            break;
        }
    }
    res->time = s->t;
    res->inBytes = s->total;
    res->outBytes = s->outBytes;
    free(s);
}

/*-*************************************
*  Test helpers
***************************************/
static int g_failures = 0;
static int g_checks = 0;

#define CHECK(cond, ...) do {                                                    \
    g_checks++;                                                                 \
    if (!(cond)) {                                                              \
        g_failures++;                                                           \
        fprintf(stderr, "%s:%d: check failed: %s : ", __FILE__, __LINE__, #cond);\
        fprintf(stderr, __VA_ARGS__);                                           \
        fprintf(stderr, "\n");                                                  \
    }                                                                           \
} while (0)

static void printResult(const char* label, const result_t* r)
{
    int i;
    if (!g_verbose) return;
    printf("  %-14s %7.1f s %7.1f MB/s  ratio %6.2f  levels %d..%d :", label, r->time, throughput(r),
           r->inBytes / r->outBytes, r->lowest, r->highest);
    for (i = 0; i < r->nbTrace && i < 24; i++) printf(" L%d@%.0f", r->traceLevel[i], r->traceTime[i]);
    if (r->nbTrace > 24) printf(" ... L%d@%.0f", r->traceLevel[r->nbTrace - 1], r->traceTime[r->nbTrace - 1]);
    printf("\n");
}

typedef struct {
    double bestThroughput;   /* best fixed level */
    int bestLevel;           /* strongest level within 2% of the best throughput */
    double bestRatio;        /* compression ratio of bestLevel */
} fixedSummary_t;

static double ratio(const result_t* r) { return r->inBytes / r->outBytes; }

/* The controller climbs slowly by design (1 level per decision, after a full cycle of workers) :
 * it favors throughput, and can leave some ratio, mostly on short streams with slow input.
 * Ratio must still stay close to the strongest fixed level which keeps up. */
#define RATIO_FLOOR 0.85

/* simulates every fixed level allowed by the scenario */
static fixedSummary_t bestFixed(const scenario_t* sc)
{
    fixedSummary_t f;
    int level;
    f.bestThroughput = 0;
    f.bestLevel = sc->minLevel;
    f.bestRatio = 0;
    for (level = sc->minLevel; level <= sc->maxLevel; level++) {
        result_t r;
        if (level == 0) continue;
        simulate(sc, ctrl_fixed, level, &r);
        /* among levels with the same throughput (e.g. all keeping up with input), prefer the strongest */
        if (throughput(&r) >= f.bestThroughput * 0.98) { f.bestLevel = level; f.bestRatio = ratio(&r); }
        if (throughput(&r) > f.bestThroughput) f.bestThroughput = throughput(&r);
    }
    return f;
}

static void run(const scenario_t* sc, result_t* adaptive, result_t* legacy, fixedSummary_t* fixed)
{
    simulate(sc, ctrl_new, 0, adaptive);
    if (legacy) simulate(sc, ctrl_legacy, 0, legacy);
    if (fixed) *fixed = bestFixed(sc);
    if (g_verbose) {
        printf("%s\n", sc->name);
        printResult("adapt", adaptive);
        if (legacy) printResult("legacy adapt", legacy);
        if (fixed) printf("  %-14s %7.1f MB/s  strongest level keeping up : %d, ratio %.2f\n", "best fixed",
                          fixed->bestThroughput, fixed->bestLevel, fixed->bestRatio);
    }
    CHECK(adaptive->completed, "%s : simulation didn't complete", sc->name);
    CHECK(adaptive->lowest >= sc->minLevel && adaptive->highest <= sc->maxLevel,
          "%s : levels %d..%d outside of bounds %d..%d", sc->name, adaptive->lowest, adaptive->highest, sc->minLevel, sc->maxLevel);
}

static scenario_t base(const char* name, int nbWorkers)
{
    scenario_t sc;
    memset(&sc, 0, sizeof(sc));
    sc.name = name;
    sc.nbWorkers = nbWorkers;
    sc.jobSize = 32;   /* --adapt sets an 8 MB window : jobs of 32 MB */
    sc.startLevel = 3;
    sc.minLevel = -5;
    sc.maxLevel = 22;
    return sc;
}

static void addSegment(scenario_t* sc, double size, dataKind_e kind)
{
    sc->segments[sc->nbSegments].size = size;
    sc->segments[sc->nbSegments].kind = kind;
    sc->nbSegments++;
}

static void addPhase(scenario_t* sc, double at, double inRate, double outRate, double cores)
{
    phase_t* const p = &sc->phases[sc->nbPhases++];
    p->at = at; p->inRate = inRate; p->outRate = outRate; p->cores = cores;
}

/*-*************************************
*  Scenarios
***************************************/

/* hard data, input limited : the level climbs to the strongest level which keeps up */
static void test_inputBound(void)
{
    scenario_t sc = base("input bound : hard data, input 20 MB/s, 4 workers", 4);
    result_t a; fixedSummary_t f;
    addSegment(&sc, 8192, data_hard);
    addPhase(&sc, 0, 20, 0, 0);
    run(&sc, &a, NULL, &f);
    CHECK(throughput(&a) >= 0.95 * 20, "throughput %.1f MB/s, input 20 MB/s", throughput(&a));
    CHECK(ratio(&a) >= RATIO_FLOOR * f.bestRatio, "ratio %.2f, strongest fixed level keeping up (%d) : %.2f", ratio(&a), f.bestLevel, f.bestRatio);
    /* levels up to 18 keep up with 20 MB/s on 4 workers : the level must get close */
    CHECK(levelAt(&a, a.time) >= 15, "level %d at the end : should reach a strong level", levelAt(&a, a.time));
    CHECK(levelAt(&a, a.time) <= 18, "level %d at the end : too slow for the input", levelAt(&a, a.time));
}

/* unlimited I/O : compression is always the bottleneck, the level goes down to the minimum */
static void test_cpuBound(void)
{
    scenario_t sc = base("cpu bound : unlimited I/O, starting at level 19, 4 workers", 4);
    result_t a, l;
    sc.startLevel = 19;
    sc.minLevel = 1;
    addSegment(&sc, 8192, data_hard);
    addPhase(&sc, 0, 0, 0, 0);
    run(&sc, &a, &l, NULL);
    CHECK(firstTimeReaching(&a, 0, 3, 1) >= 0 && firstTimeReaching(&a, 0, 3, 1) < 90,
          "level 3 reached at %.1f s : too slow", firstTimeReaching(&a, 0, 3, 1));
    CHECK(throughput(&a) > 2 * throughput(&l), "adapt %.1f MB/s vs legacy %.1f MB/s", throughput(&a), throughput(&l));
    /* the simulation reproduces #2200 : the legacy controller doesn't come down */
    CHECK(l.lowest >= 18, "legacy controller went down to level %d : simulation doesn't reproduce #2200", l.lowest);
}

/* issue #2200 : low entropy data makes the level climb, then hard data makes compression the bottleneck */
static void test_issue2200(int nbWorkers, double inRate, double jobSize, double minEfficiency)
{
    char name[128];
    scenario_t sc;
    result_t a, l; fixedSummary_t f;
    sprintf(name, "issue #2200 : 512 MB easy then 1 GB hard data, input %.0f MB/s, %d workers, %.0f MB jobs", inRate, nbWorkers, jobSize);
    sc = base(name, nbWorkers);
    sc.jobSize = jobSize;
    addSegment(&sc, 512, data_easy);
    addSegment(&sc, 1024, data_hard);
    addPhase(&sc, 0, inRate, 0, 0);
    run(&sc, &a, &l, &f);
    CHECK(throughput(&a) >= minEfficiency * f.bestThroughput, "%s : adapt %.1f MB/s, best fixed %.1f MB/s (level %d)",
          name, throughput(&a), f.bestThroughput, f.bestLevel);
    CHECK(throughput(&a) > throughput(&l), "%s : adapt %.1f MB/s vs legacy %.1f MB/s", name, throughput(&a), throughput(&l));
    CHECK(ratio(&a) >= RATIO_FLOOR * f.bestRatio, "%s : ratio %.2f, strongest fixed level keeping up (%d) : %.2f",
          name, ratio(&a), f.bestLevel, f.bestRatio);
    if (nbWorkers >= 2) {
        /* with several workers, the legacy controller remains stuck at a high level */
        CHECK(levelAt(&l, l.time) >= 17, "%s : legacy controller ends at level %d, simulation doesn't reproduce #2200", name, levelAt(&l, l.time));
    }
}

/* output limited : a stronger level shrinks output, until compression becomes the bottleneck */
static void test_outputBound(void)
{
    scenario_t sc = base("output bound : hard data, output 20 MB/s, 4 workers", 4);
    result_t a; fixedSummary_t f;
    addSegment(&sc, 1024, data_hard);
    addPhase(&sc, 0, 0, 20, 0);
    run(&sc, &a, NULL, &f);
    CHECK(throughput(&a) >= 0.85 * f.bestThroughput, "adapt %.1f MB/s, best fixed %.1f MB/s (level %d)",
          throughput(&a), f.bestThroughput, f.bestLevel);
    CHECK(a.highest > sc.startLevel, "level never went up : output is the bottleneck");
    CHECK(ratio(&a) >= RATIO_FLOOR * f.bestRatio, "ratio %.2f, strongest fixed level keeping up (%d) : %.2f", ratio(&a), f.bestLevel, f.bestRatio);
}

/* input slows down : compression gets slack, the level must go up */
static void test_inputSlowsDown(void)
{
    scenario_t sc = base("input slows down : 200 then 20 MB/s at 20 s, hard data, 4 workers", 4);
    result_t a;
    double const change = 20;
    int before;
    double reached;
    addSegment(&sc, 5120, data_hard);
    addPhase(&sc, 0, 200, 0, 0);
    addPhase(&sc, change, 20, 0, 0);
    run(&sc, &a, NULL, NULL);
    before = levelAt(&a, change);
    reached = firstTimeReaching(&a, change, before + 3, 0);
    CHECK(a.time > change + 30, "stream completed at %.1f s, before the change could be measured", a.time);
    CHECK(reached >= 0 && reached < change + 60, "level %d+3 reached at %.1f s after the input slowed down at %.0f s",
          before, reached, change);
}

/* input speeds up : compression becomes the bottleneck, the level must go down */
static void test_inputSpeedsUp(void)
{
    scenario_t sc = base("input speeds up : 20 then 200 MB/s at 200 s, hard data, 4 workers", 4);
    result_t a;
    double const change = 200;
    int before;
    double reached;
    addSegment(&sc, 8192, data_hard);
    addPhase(&sc, 0, 20, 0, 0);
    addPhase(&sc, change, 200, 0, 0);
    run(&sc, &a, NULL, NULL);
    before = levelAt(&a, change);
    reached = firstTimeReaching(&a, change, 10, 1);   /* levels <= 10 keep up with 200 MB/s */
    CHECK(before >= 12, "level %d before the change : 20 MB/s allows a strong level", before);
    CHECK(reached >= 0 && reached < change + 30, "level 10 reached at %.1f s after the input sped up at %.0f s (from level %d)",
          reached, change, before);
    CHECK(throughput(&a) >= 0.75 * 8192 / (change + (8192 - 20 * change) / 200), "throughput %.1f MB/s", throughput(&a));
}

/* other processes take CPU : compression becomes the bottleneck, then gets its cores back */
static void test_cpuContention(void)
{
    scenario_t sc = base("cpu contention : input 100 MB/s, 8 workers, 8 cores, 2 cores from 60 s to 160 s", 8);
    result_t a;
    int before, during;
    addSegment(&sc, 16384, data_hard);
    addPhase(&sc, 0, 100, 0, 8);
    addPhase(&sc, 60, 100, 0, 2);
    addPhase(&sc, 160, 100, 0, 8);
    run(&sc, &a, NULL, NULL);
    before = levelAt(&a, 60);
    during = levelAt(&a, 159);
    CHECK(firstTimeReaching(&a, 60, before - 2, 1) >= 0 && firstTimeReaching(&a, 60, before - 2, 1) < 60 + 50,
          "level %d-2 reached at %.1f s after losing cores at 60 s", before, firstTimeReaching(&a, 60, before - 2, 1));
    CHECK(firstTimeReaching(&a, 160, during + 2, 0) >= 0 && firstTimeReaching(&a, 160, during + 2, 0) < 160 + 60,
          "level %d+2 reached at %.1f s after getting cores back at 160 s", during, firstTimeReaching(&a, 160, during + 2, 0));
}

/* output device slows down : stronger compression shrinks output */
static void test_outputSlowsDown(void)
{
    scenario_t sc = base("output slows down : 200 then 15 MB/s at 8 s, input unlimited, hard data, 4 workers", 4);
    result_t a; fixedSummary_t f;
    double const change = 8;
    int before;
    double reached;
    addSegment(&sc, 8192, data_hard);
    addPhase(&sc, 0, 0, 200, 0);
    addPhase(&sc, change, 0, 15, 0);
    run(&sc, &a, NULL, &f);
    before = levelAt(&a, change);
    reached = firstTimeReaching(&a, change, before + 2, 0);
    CHECK(a.time > change + 30, "stream completed at %.1f s, before the change could be measured", a.time);
    CHECK(reached >= 0 && reached < change + 60, "level %d+2 reached at %.1f s after output slowed down at %.0f s",
          before, reached, change);
    /* following the change must do about as well as the best fixed level */
    CHECK(throughput(&a) >= 0.9 * f.bestThroughput, "adapt %.1f MB/s, best fixed %.1f MB/s (level %d)",
          throughput(&a), f.bestThroughput, f.bestLevel);
}

/* compressibility alternates : the level follows without stalling the pipeline */
static void test_alternatingData(void)
{
    scenario_t sc = base("alternating data : 8 x (256 MB easy, 256 MB hard), input 50 MB/s, 4 workers", 4);
    result_t a, l; fixedSummary_t f;
    int i;
    for (i = 0; i < 8; i++) { addSegment(&sc, 256, data_easy); addSegment(&sc, 256, data_hard); }
    addPhase(&sc, 0, 50, 0, 0);
    run(&sc, &a, &l, &f);
    CHECK(throughput(&a) >= 0.6 * f.bestThroughput, "adapt %.1f MB/s, best fixed %.1f MB/s (level %d)",
          throughput(&a), f.bestThroughput, f.bestLevel);
    CHECK(throughput(&a) > throughput(&l), "adapt %.1f MB/s vs legacy %.1f MB/s", throughput(&a), throughput(&l));
    CHECK(a.nbTrace < 120, "%d level changes : oscillating", a.nbTrace);
    CHECK(ratio(&a) >= RATIO_FLOOR * f.bestRatio, "ratio %.2f, strongest fixed level keeping up (%d) : %.2f", ratio(&a), f.bestLevel, f.bestRatio);
}

/* while the pipeline fills, the main thread reads and workers look idle, whatever the level :
 * that isn't slack, compression may become the bottleneck once all workers have a job */
static void test_startUp(int nbWorkers, double inRate, int startLevel)
{
    char name[128];
    scenario_t sc;
    result_t a;
    sprintf(name, "start up : level %d too slow, input %.0f MB/s, %d workers", startLevel, inRate, nbWorkers);
    sc = base(name, nbWorkers);
    sc.startLevel = startLevel;
    addSegment(&sc, 4096, data_hard);
    addPhase(&sc, 0, inRate, 0, 0);
    run(&sc, &a, NULL, NULL);
    CHECK(a.highest == startLevel, "%s : went up to level %d before the first jobs completed", name, a.highest);
    CHECK(levelAt(&a, a.time) < startLevel, "%s : level %d at the end, should have gone down", name, levelAt(&a, a.time));
}
static void test_startUp_T12(void) { test_startUp(12, 100, 19); }
static void test_startUp_T4(void)  { test_startUp(4, 70, 14); }

/* a level failed repeatedly, then conditions improve : its hold must expire soon enough to climb again */
static void test_holdReleased(void)
{
    scenario_t sc = base("hold released : input 60 MB/s for 150 s (level 15 fails repeatedly), then 15 MB/s, 4 workers", 4);
    result_t a;
    double const change = 150;
    double reached;
    addSegment(&sc, 12288, data_hard);
    addPhase(&sc, 0, 60, 0, 0);
    addPhase(&sc, change, 15, 0, 0);
    run(&sc, &a, NULL, NULL);
    CHECK(a.highest >= 15 && levelAt(&a, change) <= 15, "level %d at %.0f s, highest %d : level 15 should have been tried and failed",
          levelAt(&a, change), change, a.highest);
    reached = firstTimeReaching(&a, change, 17, 0);
    CHECK(reached >= 0 && reached < change + 60, "level 17 reached at %.1f s after input slowed down at %.0f s", reached, change);
}

/* a short stream with slow input : climbing slowly leaves some ratio, but throughput must keep up */
static void test_shortSlowInput(void)
{
    scenario_t sc = base("short slow input : 512 MB hard data, input 10 MB/s, 4 workers", 4);
    result_t a, l; fixedSummary_t f;
    addSegment(&sc, 512, data_hard);
    addPhase(&sc, 0, 10, 0, 0);
    run(&sc, &a, &l, &f);
    CHECK(throughput(&a) >= 0.95 * 10, "throughput %.1f MB/s, input 10 MB/s", throughput(&a));
    CHECK(ratio(&a) >= RATIO_FLOOR * f.bestRatio, "ratio %.2f, strongest fixed level keeping up (%d) : %.2f", ratio(&a), f.bestLevel, f.bestRatio);
}

/* --adapt=min=#,max=# : bounds hold under any pressure */
static void test_bounds(void)
{
    scenario_t lo = base("bounds : min 4 max 9, cpu bound", 4);
    scenario_t hi = base("bounds : min 4 max 9, input bound at 5 MB/s, 8 MB jobs", 4);
    result_t a;
    lo.startLevel = 6; lo.minLevel = 4; lo.maxLevel = 9;
    addSegment(&lo, 4096, data_hard);
    addPhase(&lo, 0, 0, 0, 0);
    run(&lo, &a, NULL, NULL);
    CHECK(levelAt(&a, a.time) == 4, "level %d at the end : cpu bound should reach min 4", levelAt(&a, a.time));
    hi.startLevel = 6; hi.minLevel = 4; hi.maxLevel = 9; hi.jobSize = 8;
    addSegment(&hi, 1024, data_hard);
    addPhase(&hi, 0, 5, 0, 0);
    run(&hi, &a, NULL, NULL);
    CHECK(levelAt(&a, a.time) == 9, "level %d at the end : input bound should reach max 9", levelAt(&a, a.time));
}

/* a stable situation must stabilize the level : no endless oscillation */
static void test_stability(void)
{
    scenario_t sc = base("stability : hard data, input 60 MB/s, 4 workers", 4);
    result_t a;
    int i, changes = 0;
    addSegment(&sc, 12288, data_hard);
    addPhase(&sc, 0, 60, 0, 0);
    run(&sc, &a, NULL, NULL);
    for (i = 0; i < a.nbTrace; i++) changes += (a.traceTime[i] > a.time / 2);
    CHECK(changes <= 12, "%d level changes in the 2nd half of a stable stream", changes);
    /* levels up to 14 keep up with 60 MB/s on 4 workers */
    CHECK(meanLevel(&a, a.time / 2, a.time) >= 12.5, "mean level %.1f in the 2nd half : should be close to 14", meanLevel(&a, a.time / 2, a.time));
    CHECK(throughput(&a) >= 0.9 * 60, "throughput %.1f MB/s, input 60 MB/s", throughput(&a));
}

static void test_issue2200_T4(void)       { test_issue2200(4, 50, 32, 0.9); }
static void test_issue2200_T1(void)       { test_issue2200(1, 50, 32, 0.9); }
static void test_issue2200_T12(void)      { test_issue2200(12, 100, 32, 0.9); }
static void test_issue2200_smallJobs(void) { test_issue2200(4, 50, 8, 0.9); }

static const struct { const char* name; void (*fn)(void); } g_tests[] = {
    { "inputBound", test_inputBound },
    { "cpuBound", test_cpuBound },
    { "issue2200", test_issue2200_T4 },
    { "issue2200-T1", test_issue2200_T1 },
    { "issue2200-T12", test_issue2200_T12 },
    { "issue2200-smallJobs", test_issue2200_smallJobs },
    { "outputBound", test_outputBound },
    { "inputSlowsDown", test_inputSlowsDown },
    { "inputSpeedsUp", test_inputSpeedsUp },
    { "cpuContention", test_cpuContention },
    { "outputSlowsDown", test_outputSlowsDown },
    { "alternatingData", test_alternatingData },
    { "startUp-T12", test_startUp_T12 },
    { "startUp-T4", test_startUp_T4 },
    { "holdReleased", test_holdReleased },
    { "shortSlowInput", test_shortSlowInput },
    { "bounds", test_bounds },
    { "stability", test_stability },
};

int main(int argc, char** argv)
{
    const char* only = NULL;
    size_t n;
    int a;
    for (a = 1; a < argc; a++) {
        if (!strcmp(argv[a], "-v")) g_verbose = 1;
        else if (!strcmp(argv[a], "-vv")) g_verbose = 2;
        else only = argv[a];
    }
    for (n = 0; n < sizeof(g_tests) / sizeof(g_tests[0]); n++)
        if (only == NULL || !strcmp(only, g_tests[n].name)) g_tests[n].fn();
    if (g_failures) {
        fprintf(stderr, "adaptSim : %d / %d checks failed \n", g_failures, g_checks);
        return 1;
    }
    printf("adaptSim : all %d checks passed \n", g_checks);
    return 0;
}
