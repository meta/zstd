Programs and scripts for automated testing of Zstandard
=======================================================

This directory contains the following programs and scripts:
- `datagen` : Synthetic and parametrable data generator, for tests
- `fullbench`  : Precisely measure speed for each zstd inner functions
- `fuzzer`  : Test tool, to check zstd integrity on target platform
- `paramgrill` : parameter tester for zstd
- `test-zstd-speed.py` : script for testing zstd speed difference between commits
- `test-zstd-versions.py` : compatibility test between zstd versions stored on Github (v0.1+)
- `zstreamtest` : Fuzzer test tool for zstd streaming API
- `legacy` : Test tool to test decoding of legacy zstd frames
- `decodecorpus` : Tool to generate valid Zstandard frames, for verifying decoder implementations
- `adapt_bench.py` : script measuring end-to-end throughput of `zstd --adapt` under I/O constraints
- `adaptTests` : deterministic tests of the `--adapt` level controller (`programs/fileio_adapt.h`)
- `adaptSim` : simulation tests of `--adapt`, under input, output and CPU limits which change over time


#### `adaptSim` - simulation tests of `--adapt`

`adaptSim` drives the real `--adapt` controller (`programs/fileio_adapt.h`) with a deterministic model
of `zstd --adapt`, so it doesn't depend on timing, and runs in a fraction of a second :
- the main thread reads 128 KB chunks from an input limited in rate, feeds the multi-threaded compressor,
  and writes output to an output limited in rate. Its time is recorded as read, wait or write, as `fileio.c` does.
- the multi-threaded compressor cuts input into jobs, a job is prepared with the current level then waits for a worker,
  workers publish output every 512 KB, and output is flushed in job order.
- each level has a speed and a ratio for hard and easy data, and workers share the available cores.
- input rate, output rate and nb of cores change over time, and compressibility changes along the stream.

Scenarios check the direction and delay of level changes after each change of conditions,
throughput against the best fixed level, compression ratio against the strongest fixed level
which keeps up, bounds, and stability.
The previous controller is modeled too, and must reproduce issue #2200.
`make test-adapt` runs it. `./adaptSim -v` prints a summary of each simulation,
`./adaptSim -vv stability` also prints each decision of the controller for one scenario.

#### `adapt_bench.py` - script for measuring `--adapt` throughput

`--adapt` selects a compression level depending on I/O conditions,
so its result depends on timing, and can't be checked by a deterministic test.
This script streams the same input through `zstd` with a limited input rate,
and drains its output with a limited output rate, or into a real file on a real device.
It compares `--adapt` with fixed levels, and optionally several `zstd` binaries.

For each run, it reports average throughput (input size / wall time), compression ratio,
and the levels selected over time.
It also reports the I/O limit : the time the run would take if compression was never the bottleneck,
given the compressed size it achieved.
`effic.` is the I/O limit divided by wall time.
A good adaptive run stays close to 100%, while compressing about as well as
the strongest fixed level which also stays close to 100%.

Timing varies between runs, so compare several of them :
`--repeat N` runs each binary in adaptive mode N times, alternating binaries,
and summarizes each with its median average throughput, its range, and the compression ratio of the median run.

`--report FILE.html` writes a self-contained HTML page (no dependency) graphing,
for each scenario, throughput against compression ratio, and for each run, input processed,
input throughput and compression level over time.
`--save FILE.json` keeps raw results, and `--load` re-renders them without running anything.
Several saved scenarios can be combined in one report,
which starts with the average throughput and the compression ratio of each `--adapt` run, per scenario.

Input is made of sections, cached in `--workdir` so that all runs read identical data :
`zeros:SIZE` (low entropy, very fast to compress), `datagen:SIZE[:COMPRESSIBILITY]`
(requires `make datagen`), and `file:PATH`.

```
# low entropy data, then harder data, with input limited to 50 MiB/s (issue #2200)
./adapt_bench.py --data zeros:512M,datagen:1G --in-rate 50 --levels 6,12 --trace

# slow output device, comparing a new build with a reference build
./adapt_bench.py --zstd new=../programs/zstd --zstd old=/path/to/zstd --in-rate 0 --out-rate 20

# real system : real input, written to a real disk (fsync'ed, included in wall time)
./adapt_bench.py --data file:backup.tar --in-rate 0 --out-file /mnt/hdd/adapt_bench.zst

# graphs : save each scenario, then combine them in one report
./adapt_bench.py --zstd new=../programs/zstd --zstd old=/path/to/zstd --title "input 50 MiB/s" --save in.json
./adapt_bench.py --zstd new=../programs/zstd --zstd old=/path/to/zstd --title "output 20 MiB/s" \
    --in-rate 0 --out-rate 20 --save out.json
./adapt_bench.py --load in.json out.json --report adapt.html
```

Use `--verify` to decompress each result and compare it with the input.
Run `./adapt_bench.py -h` for all options.


#### `test-zstd-versions.py` - script for testing zstd interoperability between versions

This script creates `versionsTest` directory to which zstd repository is cloned.
Then all tagged (released) versions of zstd are compiled.
In the following step interoperability between zstd versions is checked.

#### `automated-benchmarking.py` - script for benchmarking zstd prs to dev

This script benchmarks facebook:dev and changes from pull requests made to zstd and compares
them against facebook:dev to detect regressions. This script currently runs on a dedicated
desktop machine for every pull request that is made to the zstd repo but can also
be run on any machine via the command line interface.

There are three modes of usage for this script: fastmode will just run a minimal single
build comparison (between facebook:dev and facebook:release), onetime will pull all the current
pull requests from the zstd repo and compare facebook:dev to all of them once, continuous
will continuously get pull requests from the zstd repo and run benchmarks against facebook:dev.

```
Example usage: python automated_benchmarking.py
```

```
usage: automated_benchmarking.py [-h] [--directory DIRECTORY]
                                 [--levels LEVELS] [--iterations ITERATIONS]
                                 [--emails EMAILS] [--frequency FREQUENCY]
                                 [--mode MODE] [--dict DICT]

optional arguments:
  -h, --help            show this help message and exit
  --directory DIRECTORY
                        directory with files to benchmark
  --levels LEVELS       levels to test e.g. ('1,2,3')
  --iterations ITERATIONS
                        number of benchmark iterations to run
  --emails EMAILS       email addresses of people who will be alerted upon
                        regression. Only for continuous mode
  --frequency FREQUENCY
                        specifies the number of seconds to wait before each
                        successive check for new PRs in continuous mode
  --mode MODE           'fastmode', 'onetime', 'current', or 'continuous' (see
                        README.md for details)
  --dict DICT           filename of dictionary to use (when set, this
                        dictionary will be used to compress the files provided
                        inside --directory)
```

#### `test-zstd-speed.py` - script for testing zstd speed difference between commits

DEPRECATED

This script creates `speedTest` directory to which zstd repository is cloned.
Then it compiles all branches of zstd and performs a speed benchmark for a given list of files (the `testFileNames` parameter).
After `sleepTime` (an optional parameter, default 300 seconds) seconds the script checks repository for new commits.
If a new commit is found it is compiled and a speed benchmark for this commit is performed.
The results of the speed benchmark are compared to the previous results.
If compression or decompression speed for one of zstd levels is lower than `lowerLimit` (an optional parameter, default 0.98) the speed benchmark is restarted.
If second results are also lower than `lowerLimit` the warning e-mail is sent to recipients from the list (the `emails` parameter).

Additional remarks:
- To be sure that speed results are accurate the script should be run on a "stable" target system with no other jobs running in parallel
- Using the script with virtual machines can lead to large variations of speed results
- The speed benchmark is not performed until computers' load average is lower than `maxLoadAvg` (an optional parameter, default 0.75)
- The script sends e-mails using `mutt`; if `mutt` is not available it sends e-mails without attachments using `mail`; if both are not available it only prints a warning


The example usage with two test files, one e-mail address, and with an additional message:
```
./test-zstd-speed.py "silesia.tar calgary.tar" "email@gmail.com" --message "tested on my laptop" --sleepTime 60
```

To run the script in background please use:
```
nohup ./test-zstd-speed.py testFileNames emails &
```

The full list of parameters:
```
positional arguments:
  testFileNames         file names list for speed benchmark
  emails                list of e-mail addresses to send warnings

optional arguments:
  -h, --help            show this help message and exit
  --message MESSAGE     attach an additional message to e-mail
  --lowerLimit LOWERLIMIT
                        send email if speed is lower than given limit
  --maxLoadAvg MAXLOADAVG
                        maximum load average to start testing
  --lastCLevel LASTCLEVEL
                        last compression level for testing
  --sleepTime SLEEPTIME
                        frequency of repository checking in seconds
```

#### `decodecorpus` - tool to generate Zstandard frames for decoder testing
Command line tool to generate test .zst files.

This tool will generate .zst files with checksums,
as well as optionally output the corresponding correct uncompressed data for
extra verification.

Example:
```
./decodecorpus -ptestfiles -otestfiles -n10000 -s5
```
will generate 10,000 sample .zst files using a seed of 5 in the `testfiles` directory,
with the zstd checksum field set,
as well as the 10,000 original files for more detailed comparison of decompression results.

```
./decodecorpus -t -T1mn
```
will choose a random seed, and for 1 minute,
generate random test frames and ensure that the
zstd library correctly decompresses them in both simple and streaming modes.

#### `paramgrill` - tool for generating compression table parameters and optimizing parameters on file given constraints

Full list of arguments
```
 -T#          : set level 1 speed objective
 -B#          : cut input into blocks of size # (default : single block)
 -S           : benchmarks a single run (example command: -Sl3w10h12)
    w# - windowLog
    h# - hashLog
    c# - chainLog
    s# - searchLog
    l# - minMatch
    t# - targetLength
    S# - strategy
    L# - level
 --zstd=      : Single run, parameter selection syntax same as zstdcli with more parameters
                    (Added forceAttachDictionary / fadt)
                    When invoked with --optimize, this represents the sample to exceed.
 --optimize=  : find parameters to maximize compression ratio given parameters
                    Can use all --zstd= commands to constrain the type of solution found in addition to the following constraints
    cSpeed=   : Minimum compression speed
    dSpeed=   : Minimum decompression speed
    cMem=     : Maximum compression memory
    lvl=      : Searches for solutions which are strictly better than that compression lvl in ratio and cSpeed,
    stc=      : When invoked with lvl=, represents percentage slack in ratio/cSpeed allowed for a solution to be considered (Default 100%)
              : In normal operation, represents percentage slack in choosing viable starting strategy selection in choosing the default parameters
                    (Lower value will begin with stronger strategies) (Default 90%)
    speedRatio=   (accepts decimals)
              : determines value of gains in speed vs gains in ratio
                    when determining overall winner (default 5 (1% ratio = 5% speed)).
    tries=    : Maximum number of random restarts on a single strategy before switching (Default 5)
                    Higher values will make optimizer run longer, more chances to find better solution.
    memLog    : Limits the log of the size of each memotable (1 per strategy). Will use hash tables when state space is larger than max size.
                    Setting memLog = 0 turns off memoization
 --display=   : specify which parameters are included in the output
                    can use all --zstd parameter names and 'cParams' as a shorthand for all parameters used in ZSTD_compressionParameters
                    (Default: display all params available)
 -P#          : generated sample compressibility (when no file is provided)
 -t#          : Caps runtime of operation in seconds (default: 99999 seconds (about 27 hours))
 -v           : Prints Benchmarking output
 -D           : Next argument dictionary file
 -s           : Benchmark all files separately
 -q           : Quiet, repeat for more quiet
                  -q Prints parameters + results whenever a new best is found
                  -qq Only prints parameters whenever a new best is found, prints final parameters + results
                  -qqq Only print final parameters + results
                  -qqqq Only prints final parameter set in the form --zstd=
 -v           : Verbose, cancels quiet, repeat for more volume
                  -v Prints all candidate parameters and results

```
 Any inputs afterwards are treated as files to benchmark.
