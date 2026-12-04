#!/bin/sh

set -e

# The interposer requires a native 64-bit Linux binary.
[ -z "${EXEC_PREFIX:-}" ] || exit 0
[ "$(uname -s)" = Linux ] || exit 0
[ "$(getconf LONG_BIT)" = 64 ] || exit 0
zstd --version | grep -Fq '(64-bit)' || exit 0

${CC:-cc} -Wall -Wextra -Werror -shared -fPIC \
    "$COMMON/parent-race.c" -ldl -o parent-race.so
TEST_ROOT=$PWD
SO="$PWD/parent-race.so"

printf 'chosen content\n' > payload
zstd -q payload -o payload.zst

# race <scenario> <source> <zstd options...> :
# right after zstd opens <scenario>/work/<source>, work/ is swapped for a
# symlink to protected/. The output must still go next to the source,
# into what is now held/, never into protected/.
race() {
    scenario=$1 src=$2
    shift 2
    (
        cd "$scenario"
        LD_PRELOAD="$SO" \
            ZSTD_TEST_PARENT_RACE_WHEN=open \
            ZSTD_TEST_PARENT_RACE_TARGET="work/$src" \
            ZSTD_TEST_PARENT_RACE_PARENT=work \
            ZSTD_TEST_PARENT_RACE_SAVED=held \
            ZSTD_TEST_PARENT_RACE_REPLACEMENT="$PWD/protected" \
            zstd -q "$@" "work/$src" 2> stderr
        grep -Fxq 'parent-race: changed parent on open' stderr
        [ -L work ] || die "$scenario: source parent was not replaced"
    )
}

# Decompression
mkdir -p dec/work dec/protected
cp payload.zst dec/work/job.zst
race dec job.zst -d
[ ! -e dec/protected/job ] || die 'decompressed output created in the swapped-in directory'
cmp payload dec/held/job

# Compression
mkdir -p cmp/work cmp/protected
cp payload cmp/work/job
race cmp job
[ ! -e cmp/protected/job.zst ] || die 'compressed output created in the swapped-in directory'
zstd -dcq cmp/held/job.zst | cmp payload -

# --force : the existing output is checked and removed next to the source
mkdir -p force/work force/protected
cp payload.zst force/work/job.zst
printf 'stale output\n' > force/work/job
printf 'protected content\n' > force/protected/job
cp force/protected/job force/sentinel
race force job.zst -d -f
cmp force/sentinel force/protected/job
cmp payload force/held/job

independentFail() {
    printf '%s: %s\n' "$scenario" "$*" >&2
    exit 1
}

# The output parent can be unrelated to the source parent. Replace it while
# the source is opening; creation and overwrite decisions must use held/.
independentRace() (
    operation=$1 layout=$2 mode=$3
    scenario="independent-$operation-$layout-$mode"
    source=job output=job.zst input="$TEST_ROOT/payload"
    set -- -q --rm
    if [ "$operation" = decompress ]; then
        source=job.zst output=job input="$TEST_ROOT/payload.zst"
        set -- "$@" -d
    fi
    mkdir -p "$scenario/src" "$scenario/out" "$scenario/protected" || independentFail 'mkdir failed'
    cd "$scenario" || independentFail 'chdir failed'
    cp "$input" "src/$source" || independentFail 'cannot prepare source'
    if [ "$mode" != create ]; then
        printf 'existing output\n' > expected || independentFail 'cannot prepare existing output'
        cp expected "out/$output" || independentFail 'cannot prepare output'
    fi
    if [ "$mode" = force ]; then
        printf 'protected content\n' > sentinel || independentFail 'cannot prepare sentinel'
        cp sentinel "protected/$output" || independentFail 'cannot prepare protected output'
        set -- "$@" -f
    fi
    if [ "$layout" = explicit ]; then
        set -- "$@" -o "out/$output"
    else
        set -- "$@" --output-dir-flat out
    fi

    status=0
    LD_PRELOAD="$SO" \
        ZSTD_TEST_PARENT_RACE_WHEN=open \
        ZSTD_TEST_PARENT_RACE_TARGET="src/$source" \
        ZSTD_TEST_PARENT_RACE_PARENT=out \
        ZSTD_TEST_PARENT_RACE_SAVED=held \
        ZSTD_TEST_PARENT_RACE_REPLACEMENT="$PWD/protected" \
        zstd "$@" "src/$source" > stdout 2> stderr || status=$?
    grep -Fxq 'parent-race: changed parent on open' stderr || independentFail 'race did not trigger'
    [ -L out ] && [ -d held ] || independentFail 'output parent was not retained'
    [ ! -s stdout ] || independentFail 'file processing wrote to stdout'
    if [ "$mode" = force ]; then
        cmp -s sentinel "protected/$output" || independentFail 'protected output was modified'
    else
        [ ! -e "protected/$output" ] && [ ! -L "protected/$output" ] \
            || independentFail 'output was created in the replacement directory'
    fi

    if [ "$mode" = refuse ]; then
        [ "$status" -eq 1 ] || independentFail "existing output was not rejected: $status"
        cmp -s expected "held/$output" || independentFail 'existing output was modified'
        cmp -s "$input" "src/$source" || independentFail 'rejected source was changed or removed'
    else
        [ "$status" -eq 0 ] || independentFail "unexpected exit status: $status"
        if [ "$operation" = compress ]; then
            zstd -dcq "held/$output" > decoded || independentFail 'invalid compressed output'
        else
            cp "held/$output" decoded || independentFail 'missing decompressed output'
        fi
        cmp -s "$TEST_ROOT/payload" decoded || independentFail 'unexpected output contents'
        [ ! -e "src/$source" ] || independentFail '--rm left the source behind'
    fi
)

# A failed parent lookup must not fall back to resolving the pathname again.
# Make that pathname usable immediately after the real ENOENT/EACCES failure.
parentError() (
    operation=$1 layout=$2 failure=$3 mode=$4
    scenario="parent-error-$operation-$layout-$failure-$mode"
    if [ "$failure" = denied ] && [ "$(id -u)" -eq 0 ]; then exit 0; fi
    source=job other=other output=job.zst input="$TEST_ROOT/payload"
    set -- -q -f --rm
    if [ "$operation" = decompress ]; then
        source=job.zst other=other.zst output=job input="$TEST_ROOT/payload.zst"
        set -- "$@" -d
    fi
    mkdir -p "$scenario/src" "$scenario/work" "$scenario/protected/out" || independentFail 'mkdir failed'
    cd "$scenario" || independentFail 'chdir failed'
    trap 'chmod u+rwx held 2>/dev/null || :; [ -L work ] || chmod u+rwx work' 0
    cp "$input" "src/$source" || independentFail 'cannot prepare source'
    cp "$input" "src/$other" || independentFail 'cannot prepare second source'
    error='No such file or directory'
    if [ "$failure" = denied ]; then
        mkdir work/out || independentFail 'cannot prepare inaccessible parent'
        chmod 000 work || independentFail 'cannot remove parent permissions'
        error='Permission denied'
    fi
    if [ "$layout" = shared ]; then
        output=combined
    fi
    if [ "$mode" = force ]; then
        printf 'protected content\n' > sentinel || independentFail 'cannot prepare sentinel'
        cp sentinel "protected/out/$output" || independentFail 'cannot prepare protected output'
    fi
    if [ "$layout" = flat ]; then
        set -- "$@" --output-dir-flat work/out "src/$source"
    else
        set -- "$@" -o "work/out/$output" "src/$source"
        [ "$layout" != shared ] || set -- "$@" "src/$other"
    fi

    status=0
    LD_PRELOAD="$SO" \
        ZSTD_TEST_PARENT_RACE_WHEN=parent-open-error \
        ZSTD_TEST_PARENT_RACE_TARGET=work/out/ \
        ZSTD_TEST_PARENT_RACE_PARENT=work \
        ZSTD_TEST_PARENT_RACE_SAVED=held \
        ZSTD_TEST_PARENT_RACE_REPLACEMENT="$PWD/protected" \
        zstd "$@" > stdout 2> stderr || status=$?
    grep -Fxq "parent-race: parent open failed: $error" stderr || independentFail 'expected open failure did not occur'
    grep -Fxq 'parent-race: changed parent on parent-open-error' stderr || independentFail 'race did not trigger'
    [ -L work ] && [ -d held ] || independentFail 'output ancestor was not replaced'
    [ ! -s stdout ] || independentFail 'rejected output produced stdout data'
    if [ "$mode" = force ]; then
        cmp -s sentinel "protected/out/$output" || independentFail 'protected output was modified'
    else
        [ ! -e "protected/out/$output" ] && [ ! -L "protected/out/$output" ] \
            || independentFail 'output was created after the parent lookup failed'
    fi
    [ "$status" -eq 1 ] || independentFail "parent-open failure was not reported: $status"
    grep -Fxq "zstd: cannot open output directory for work/out/$output: $error" stderr \
        || independentFail 'missing original parent-open error'
    cmp -s "$input" "src/$source" || independentFail 'source was changed or removed'
    cmp -s "$input" "src/$other" || independentFail 'second source was changed or removed'
)

# Run all cases even when testing a CLI that still has the regression.
failed=0
for operation in compress decompress; do
    for layout in explicit flat; do
        for mode in create force refuse; do
            if independentRace "$operation" "$layout" "$mode"; then :; else failed=1; fi
        done
    done
done
for operation in compress decompress; do
    for layout in explicit flat shared; do
        for failure in missing denied; do
            for mode in create force; do
                if parentError "$operation" "$layout" "$failure" "$mode"; then :; else failed=1; fi
            done
        done
    done
done
exit "$failed"
