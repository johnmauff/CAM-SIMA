#!/bin/bash
# Configure, build and run the scheme I/O capture replay tests in the
# capture directories listed below.
#
# Usage:
#   build_capture_tests.sh [--arch cpu|gpu] [--tests name[,name...]] [--jobs N]
#                          [--capture-dir DIR] [--build-name NAME]
#                          [--compiler nvhpc|gnu] [--scheme-root DIR] [--ranks R1,R2,...]
#                          [--acc-flags "FLAGS"] [--schemes S1,S2,...] [--compile-flags FILE]
#
#   --arch cpu   (default) CPU build in <dir>/build
#   --arch gpu   OpenACC build (-DOPENACC=ON) in <dir>/build_gpu; run on a
#                GPU node so ctest can use the GPU
#   --tests      comma-separated directories to run, with or without the
#                capture_ prefix, e.g. --tests rrtmgp,cam4,gw_cam4
#                (default: every directory in DIRS)
#   --jobs N     parallel compile jobs (default 8); the tests still run one at a time
#   --capture-dir DIR
#                run the drivers against the captures in DIR (-DCCPP_CAPTURE_DIR)
#                instead of their own, e.g. another compiler's capture of the
#                same case; needs exactly one --tests directory and --build-name
#   --build-name NAME
#                build directory <dir>/NAME instead of build / build_gpu
#   --compiler nvhpc|gnu
#                nvfortran (default) or gfortran (gcc/14.3.0, as the gnu cases;
#                CPU only, default build directory build_gnu). Use the compiler
#                the capture's directory was written by: its
#                capture_compile_flags.txt holds that compiler's flags
#   --scheme-root DIR
#                build the scheme sources from DIR (-DCCPP_CAPTURE_SCHEME_ROOT,
#                the ncar_ccpp top level) instead of the checkout the drivers
#                were generated from, e.g. an instrumented copy; needs --build-name
#   --ranks R1,R2,...
#                run only these ranks' tests (test_<scheme>_rank<r>) of a capture by
#                rank; tests without a rank suffix still run. Builds everything.
#   --acc-flags "FLAGS"
#                OpenACC compile and link flags of a GPU build
#                (-DCCPP_CAPTURE_ACC_FLAGS, default "-acc"; the generated CMake
#                still adds -gpu=cc80,nofma,math_uniform), e.g.
#                "-acc -gpu=lineinfo -Minfo=accel" for profiling. Always passed,
#                so the next run without it goes back to "-acc"; changing it
#                rebuilds everything, so use it with --build-name.
#   --schemes S1,S2,...
#                build and run only these schemes' drivers (test_<scheme>, all
#                their ranks unless --ranks), e.g. --schemes mp_tempo; their rows
#                of gpu_kernels.txt are updated, the others kept
#   --compile-flags FILE
#                per-source compile flags from FILE instead of the capture's own
#                capture_compile_flags.txt (-DCCPP_CAPTURE_COMPILE_FLAGS), e.g. a
#                copy with other optimization flags; needs --build-name. Always
#                passed, so a later run without it uses the capture's file again
#
# The build uses -k (keep going), so a driver that fails to compile does
# not stop the others; ctest then runs the drivers that did build (a failed
# driver's previous binary is removed, so it is never run stale). A
# directory without a CMakeLists.txt (its capture case has not run yet) is
# skipped. Each directory's full output is also written to
# <dir>/<build dir>/build_capture_tests.log, and a summary of every
# directory is printed at the end.

# Lives in CAM-SIMA's tools/ (run it through a symlink from the capture root,
# e.g. /glade/derecho/scratch/dennis/build_capture_tests.sh).
# ROOT: the directory holding the capture_* directories (CCPP_CAPTURE_ROOT
# overrides). PHYS: the ncar_ccpp tree of the CAM-SIMA checkout this script is
# in (the drivers' scheme sources, for the ON-GPU attribution), found through
# the symlink.
ROOT=${CCPP_CAPTURE_ROOT:-/glade/derecho/scratch/dennis}
SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
PHYS=$(cd "$SCRIPT_DIR/../src/physics/ncar_ccpp" && pwd)

# Directories matching capture_* (written out explicitly; edit to add or remove).
DIRS=(
    capture_beljaars
    capture_cam4
    capture_F2000_C4
    capture_dme_adjust
    capture_FKESSLER.mpas
    capture_FKESSLER.se_cslam
    capture_FPHYStest.kessler
    capture_gw_cam4
    capture_hack_shallow
    capture_held_suarez
    capture_pumas
    capture_rk_stratiform
    capture_rrtmgp
    capture_zm
    capture_uw_vdiff
    capture_hb_vdiff
    capture_tj2016_after
    capture_tj2016_before
    capture_cloud_water
    capture_trcdata_bam
    capture_microp_aero_bam
    capture_mcsp
    capture_gw_cam7
    capture_tempo
)

# Extra sources for a directory's support library (CCPP_CAPTURE_EXTRA_SOURCES,
# ;-separated), e.g. [capture_x]="$PHYS/schemes/.../foo.F90". Empty: the
# capture_pumas pumas_kinds.F90 workaround is gone -- since
# scheme-io-capture-kinds-deps (xdsl-ccpp PR #193, recaptured as c03c) the
# generated CMakeLists.txt builds the kind modules ccpp_kinds uses itself,
# and adding pumas_kinds.F90 here would put it in the library twice.
declare -A EXTRA_SOURCES=(
)

usage() {
    sed -n '5,52p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 1
}

ARCH=cpu
TESTS=""
JOBS=8
CAPTURE_DIR=""
BUILD_NAME_OPT=""
COMPILER=nvhpc
SCHEME_ROOT=""
RANKS=""
ACC_FLAGS=""
SCHEMES=""
COMPILE_FLAGS_FILE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --arch)    [ $# -ge 2 ] || usage; ARCH=$2; shift 2 ;;
        --arch=*)  ARCH=${1#--arch=}; shift ;;
        --tests)   [ $# -ge 2 ] || usage; TESTS=$2; shift 2 ;;
        --tests=*) TESTS=${1#--tests=}; shift ;;
        --jobs|-j) [ $# -ge 2 ] || usage; JOBS=$2; shift 2 ;;
        --jobs=*)  JOBS=${1#--jobs=}; shift ;;
        --capture-dir)   [ $# -ge 2 ] || usage; CAPTURE_DIR=$2; shift 2 ;;
        --capture-dir=*) CAPTURE_DIR=${1#--capture-dir=}; shift ;;
        --build-name)    [ $# -ge 2 ] || usage; BUILD_NAME_OPT=$2; shift 2 ;;
        --build-name=*)  BUILD_NAME_OPT=${1#--build-name=}; shift ;;
        --compiler)      [ $# -ge 2 ] || usage; COMPILER=$2; shift 2 ;;
        --compiler=*)    COMPILER=${1#--compiler=}; shift ;;
        --scheme-root)   [ $# -ge 2 ] || usage; SCHEME_ROOT=$2; shift 2 ;;
        --scheme-root=*) SCHEME_ROOT=${1#--scheme-root=}; shift ;;
        --ranks)         [ $# -ge 2 ] || usage; RANKS=$2; shift 2 ;;
        --ranks=*)       RANKS=${1#--ranks=}; shift ;;
        --acc-flags)     [ $# -ge 2 ] || usage; ACC_FLAGS=$2; shift 2 ;;
        --acc-flags=*)   ACC_FLAGS=${1#--acc-flags=}; shift ;;
        --schemes)       [ $# -ge 2 ] || usage; SCHEMES=$2; shift 2 ;;
        --schemes=*)     SCHEMES=${1#--schemes=}; shift ;;
        --compile-flags)   [ $# -ge 2 ] || usage; COMPILE_FLAGS_FILE=$2; shift 2 ;;
        --compile-flags=*) COMPILE_FLAGS_FILE=${1#--compile-flags=}; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown argument: $1" >&2; usage ;;
    esac
done

[[ $JOBS =~ ^[1-9][0-9]*$ ]] || { echo "--jobs must be a positive integer, not '$JOBS'" >&2; usage; }
[ -z "$RANKS" ] || [[ $RANKS =~ ^[0-9]+(,[0-9]+)*$ ]] || {
    echo "--ranks must be comma-separated rank numbers, not '$RANKS'" >&2; usage; }
SCHEMES=${SCHEMES// /}
[ -z "$SCHEMES" ] || [[ $SCHEMES =~ ^[A-Za-z0-9_]+(,[A-Za-z0-9_]+)*$ ]] || {
    echo "--schemes must be comma-separated scheme names, not '$SCHEMES'" >&2; usage; }

# True when test_<scheme> (a driver name) is selected by --schemes (always without it).
selected() {
    [ -z "$SCHEMES" ] || [[ ",$SCHEMES," == *",${1#test_},"* ]]
}

case "$ARCH" in
    cpu) BUILD_NAME=build;     CMAKE_EXTRA=() ;;
    gpu) BUILD_NAME=build_gpu; CMAKE_EXTRA=(-DOPENACC=ON) ;;
    *)   echo "--arch must be cpu or gpu, not '$ARCH'" >&2; usage ;;
esac

# OpenACC flags: always passed in a GPU build, since CCPP_CAPTURE_ACC_FLAGS is
# a CMake cache variable and a reused build directory would otherwise keep a
# one-off profiling value.
if [ "$ARCH" = gpu ]; then
    CMAKE_EXTRA+=("-DCCPP_CAPTURE_ACC_FLAGS=${ACC_FLAGS:--acc}")
elif [ -n "$ACC_FLAGS" ]; then
    echo "--acc-flags needs --arch gpu" >&2; usage
fi

# Compiler: a build directory is tied to one compiler (CMake caches it), so
# gnu builds default to their own directory.
case "$COMPILER" in
    nvhpc) FC=nvfortran; COMPILER_MODULES=(nvhpc netcdf)
           # GPU builds use the CUDA that CAM-SIMA's Derecho nvhpc builds load
           # (ccs_config config_machines.xml): without the module nvfortran uses
           # its bundled CUDA (13.0), whose device objects nvlink 12.9 rejects
           # ("ABI version '8' is incompatible"), so a build directory must not
           # mix the two. ncu also comes from this module.
           [ "$ARCH" = gpu ] && COMPILER_MODULES+=(cuda/12.9) ;;
    gnu)   FC=gfortran;  COMPILER_MODULES=(gcc/14.3.0 netcdf)
           [ "$ARCH" = cpu ] || { echo "--compiler gnu is CPU only (--arch cpu)" >&2; usage; }
           BUILD_NAME=build_gnu ;;
    *)     echo "--compiler must be nvhpc or gnu, not '$COMPILER'" >&2; usage ;;
esac

if [ -n "$BUILD_NAME_OPT" ]; then
    [[ $BUILD_NAME_OPT =~ ^[A-Za-z0-9._-]+$ ]] || {
        echo "--build-name must be a plain directory name, not '$BUILD_NAME_OPT'" >&2; usage; }
    BUILD_NAME=$BUILD_NAME_OPT
fi

# Another capture's data: its own build directory, so the replay of the
# drivers' own capture (in build / build_gpu) is not overwritten. Always
# passed, empty for the drivers' own data: CCPP_CAPTURE_DIR is a CMake cache
# variable, and a reused build directory would otherwise keep an old value.
if [ -n "$CAPTURE_DIR" ]; then
    [ -n "$BUILD_NAME_OPT" ] || {
        echo "--capture-dir needs --build-name (keeps the drivers' own replay in $BUILD_NAME)" >&2; usage; }
    [ -d "$CAPTURE_DIR" ] || { echo "--capture-dir: no directory '$CAPTURE_DIR'" >&2; exit 1; }
    CAPTURE_DIR=$(cd "$CAPTURE_DIR" && pwd)
fi
CMAKE_EXTRA+=("-DCCPP_CAPTURE_DIR=$CAPTURE_DIR")

# Per-source compile flags: always passed (a CMake cache variable, so a reused
# build directory would otherwise keep another file); another file needs its
# own build directory.
if [ -n "$COMPILE_FLAGS_FILE" ]; then
    [ -n "$BUILD_NAME_OPT" ] || {
        echo "--compile-flags needs --build-name (keeps the regular replay in $BUILD_NAME)" >&2; usage; }
    [ -f "$COMPILE_FLAGS_FILE" ] || { echo "--compile-flags: no file '$COMPILE_FLAGS_FILE'" >&2; exit 1; }
    COMPILE_FLAGS_FILE=$(cd "$(dirname "$COMPILE_FLAGS_FILE")" && pwd)/$(basename "$COMPILE_FLAGS_FILE")
fi

# Another scheme source tree: passed only when given (an empty value would
# blank the generated default), so it needs its own build directory.
if [ -n "$SCHEME_ROOT" ]; then
    [ -n "$BUILD_NAME_OPT" ] || {
        echo "--scheme-root needs --build-name (keeps the regular replay in $BUILD_NAME)" >&2; usage; }
    [ -d "$SCHEME_ROOT/schemes" ] || {
        echo "--scheme-root: '$SCHEME_ROOT' has no schemes/ directory (give the ncar_ccpp top level)" >&2; exit 1; }
    SCHEME_ROOT=$(cd "$SCHEME_ROOT" && pwd)
    CMAKE_EXTRA+=("-DCCPP_CAPTURE_SCHEME_ROOT=$SCHEME_ROOT")
fi

if [ -n "$TESTS" ]; then
    SELECTED=()
    IFS=',' read -ra names <<< "$TESTS"
    for n in "${names[@]}"; do
        n=${n// /}
        [ -n "$n" ] || continue
        [[ $n == capture_* ]] || n=capture_$n
        if [ ! -d "$ROOT/$n" ]; then
            echo "No directory $ROOT/$n" >&2
            exit 1
        fi
        SELECTED+=("$n")
    done
else
    SELECTED=("${DIRS[@]}")
fi
if [ -n "$CAPTURE_DIR" ] && [ ${#SELECTED[@]} -ne 1 ]; then
    echo "--capture-dir needs exactly one --tests directory" >&2
    exit 1
fi

# Load the compiler and NetCDF modules (the module function is not always
# defined in a non-interactive shell).
if ! type module >/dev/null 2>&1 && [ -f /etc/profile.d/z00_modules.sh ]; then
    source /etc/profile.d/z00_modules.sh
fi
module load "${COMPILER_MODULES[@]}" || { echo "module load ${COMPILER_MODULES[*]} failed" >&2; exit 1; }

# Replays here are bit-for-bit checks (CPU and GPU against the nvhpc CPU
# capture): never let a CCPP_CAPTURE_TOLERANCE in the caller's environment
# loosen the drivers' tolerance of 0.
if [ -n "${CCPP_CAPTURE_TOLERANCE+x}" ]; then
    echo "Note: ignoring CCPP_CAPTURE_TOLERANCE=$CCPP_CAPTURE_TOLERANCE (replays are bit-for-bit)" >&2
    unset CCPP_CAPTURE_TOLERANCE
fi

# GPU tracking: with NV_ACC_NOTIFY=1 the nvhpc OpenACC runtime prints a
# "launch CUDA kernel file=... function=... line=..." line for every kernel
# launch. A replay that launches none ran entirely on the CPU, i.e. its
# scheme is not GPU-enabled yet. Kept as is if already set (e.g. 3 to also
# see data transfers).
export NV_ACC_NOTIFY=${NV_ACC_NOTIFY:-1}
GPU_STATUS=$ROOT/capture_gpu_status.txt

# Writes <build>/gpu_kernels.txt from the GPU ctest log: one line per test
#   <dir> <test> <ON-GPU|CALLEE-GPU|CPU-ONLY|NOT-BUILT|FAILED> <own> <launches> <routines>
# <launches> counts every kernel launch in the replay; <own> only those whose
# file= is the scheme's own source (the source in test_<scheme>.cmake that
# defines a <scheme>_<phase> subroutine). ON-GPU needs own > 0: a scheme
# whose launches all come from what it calls (e.g. wv_saturation's qsat
# kernels, PUMAS's kernels under micro_pumas_ccpp) is CALLEE-GPU.
gpu_kernel_report() {
    local name=$1 build=$2 frag t s src own
    local log=$build/Testing/Temporary/LastTest.log out=$build/gpu_kernels.txt
    local keep=$build/gpu_kernels.keep
    # With --schemes, keep the other schemes' rows from earlier runs.
    : > "$keep"
    if [ -n "$SCHEMES" ] && [ -f "$out" ]; then
        awk -v S=",$SCHEMES," 'index(S, "," $2 ",") == 0' "$out" > "$keep"
    fi
    : > "$out"
    for frag in "$ROOT/$name"/test_*.cmake; do
        [ -e "$frag" ] || continue
        t=$(basename "$frag" .cmake)
        selected "$t" || continue
        if [ ! -x "$build/$t" ]; then
            printf '%s %s NOT-BUILT 0 0 -\n' "$name" "${t#test_}" >> "$out"
            continue
        fi
        # The scheme's own source(s), colon-separated, as absolute paths
        # (the form NV_ACC_NOTIFY prints in file=).
        s=${t#test_}
        own=""
        while read -r src; do
            src=${src//\$\{CCPP_CAPTURE_SCHEME_ROOT\}/$PHYS}
            [ -f "$src" ] || continue
            # Procedure prefixes (pure, elemental, ...) may precede "subroutine".
            if grep -qiE "^[[:space:]]*((pure|impure|elemental|recursive|module)[[:space:]]+)*subroutine[[:space:]]+${s}_(register|init|timestep_init|run|timestep_final|final)[[:space:]]*(\(|$)" "$src"; then
                own="$own:$src"
            fi
        done < <(grep -o '"[^"]*\.[Ff]90"' "$frag" | tr -d '"')
        # This test's blocks of LastTest.log, from each "Test:" line to its
        # result: test_<scheme>, or test_<scheme>_rank<r> per captured rank
        # (scheme-io-capture-rank-select); launches are summed over ranks.
        awk -v T="$t" -v D="$name" -v S="$s" -v OWN="$own:" '
            $0 ~ "^[0-9]+/[0-9]+ Test: " T "(_rank[0-9]+)?$" { on = 1; next }
            on && /launch CUDA kernel/ {
                n++
                if (match($0, /function=[^ ]+/)) f[substr($0, RSTART + 9, RLENGTH - 9)] = 1
                if (match($0, /file=[^ ]+/) && index(OWN, ":" substr($0, RSTART + 5, RLENGTH - 5) ":")) m++
            }
            on && /^Test (Passed|Failed)/ { if (res != "Failed") res = ($0 ~ /Failed/) ? "Failed" : "Passed"; on = 0 }
            END {
                fl = ""; for (k in f) fl = fl (fl ? "," : "") k
                if (res == "Failed")  st = "FAILED"
                else if (m > 0)       st = "ON-GPU"
                else if (n > 0)       st = "CALLEE-GPU"
                else                  st = "CPU-ONLY"
                printf "%s %s %s %d %d %s\n", D, S, st, m, n, (fl ? fl : "-")
            }' "$log" >> "$out"
    done
    if [ -s "$keep" ]; then
        sort -k2,2 "$out" "$keep" -o "$out"
    fi
    rm -f "$keep"
    echo
    echo "GPU kernel launches per test ($name):"
    column -t "$out"
}

# Runs configure, build and test for one directory; returns a summary line
# on fd 3.
run_one() {
    local name=$1 dir=$ROOT/$1 build=$ROOT/$1/$BUILD_NAME
    local extra=()
    if [ -n "${EXTRA_SOURCES[$name]:-}" ]; then
        extra=("-DCCPP_CAPTURE_EXTRA_SOURCES=${EXTRA_SOURCES[$name]}")
    fi

    local cflags_file=${COMPILE_FLAGS_FILE:-$dir/capture_compile_flags.txt}
    if ! cmake -S "$dir" -B "$build" -DCMAKE_Fortran_COMPILER=$FC \
            "${CMAKE_EXTRA[@]}" "${extra[@]}" "-DCCPP_CAPTURE_COMPILE_FLAGS=$cflags_file"; then
        echo "$name: CONFIGURE FAILED" >&3
        return
    fi

    # Make's module dependencies keep a parallel Fortran build in order.
    local targets=() frag t
    if [ -n "$SCHEMES" ]; then
        for frag in "$dir"/test_*.cmake; do
            [ -e "$frag" ] || continue
            t=$(basename "$frag" .cmake)
            selected "$t" && targets+=(--target "$t")
        done
        if [ ${#targets[@]} -eq 0 ]; then
            echo "$name: no driver for --schemes $SCHEMES" >&3
            return
        fi
    fi
    local build_out=$build/build_output.tmp
    cmake --build "$build" --parallel "$JOBS" "${targets[@]}" -- -k 2>&1 | tee "$build_out"

    # A driver whose compile or link failed keeps its previous binary, which ctest
    # would run and "pass": remove it, so it counts as not built. Make (-k) names
    # each such target in "Target 'CMakeFiles/test_<scheme>.dir/...' not remade".
    for t in $(sed -n "s/.*Target 'CMakeFiles\/\(test_[A-Za-z0-9_]*\)\.dir\/[a-z]*' not remade.*/\1/p" \
            "$build_out" | sort -u); do
        if [ -e "$build/$t" ]; then
            echo "Removing stale $build/$t (its build failed)"
            rm -f "$build/$t"
        fi
    done
    rm -f "$build_out"

    # Which drivers did not build?
    local missing=()
    for frag in "$dir"/test_*.cmake; do
        [ -e "$frag" ] || continue
        t=$(basename "$frag" .cmake)
        selected "$t" || continue
        [ -x "$build/$t" ] || missing+=("${t#test_}")
    done

    # LastTestsFailed.log lines are "<n>:test_<scheme>" or
    # "<n>:test_<scheme>_rank<r>"; ctest does not rewrite it when every test
    # passes, so remove the previous run's copy. A scheme fails when any of
    # its ranks does.
    local failed="" failed_tests="" flog=$build/Testing/Temporary/LastTestsFailed.log
    rm -f "$flog"
    local ctest_sel=()
    if [ -n "$SCHEMES" ]; then
        ctest_sel=(-R "^test_(${SCHEMES//,/|})(_rank[0-9]+)?\$")
    fi
    if [ -n "$RANKS" ]; then
        local keep="," r skip=()
        keep=",$RANKS,"
        for r in $(ctest --test-dir "$build" -N 2>/dev/null | sed -n 's/.*_rank\([0-9][0-9]*\)$/\1/p' | sort -un); do
            [[ $keep == *",$r,"* ]] || skip+=("$r")
        done
        [ ${#skip[@]} -gt 0 ] && ctest_sel+=(-E "_rank($(IFS='|'; echo "${skip[*]}"))\$")
        echo "Ranks $RANKS only: excluding ranks ${skip[*]:-none}"
    fi
    ctest --test-dir "$build" --output-on-failure "${ctest_sel[@]}"
    if [ -f "$flog" ]; then
        failed_tests=$(sed -n 's/^[0-9]*:test_\(.*\)/\1/p' "$flog")
        failed=$(printf '%s\n' $failed_tests | sed 's/_rank[0-9]*$//' | sort -u)
    fi

    if [ "$ARCH" = gpu ]; then
        gpu_kernel_report "$name" "$build"
    fi
    # Tests that failed to run because they did not build are listed above.
    local ran_failed=()
    for t in $failed; do
        [[ " ${missing[*]} " == *" $t "* ]] || ran_failed+=("$t")
    done

    local total=0
    for frag in "$dir"/test_*.cmake; do
        [ -e "$frag" ] && selected "$(basename "$frag" .cmake)" && total=$((total + 1))
    done
    local passed=$((total - ${#missing[@]} - ${#ran_failed[@]}))

    local line="$name: $total tests: $passed passed, ${#ran_failed[@]} failed, ${#missing[@]} not built"
    [ ${#ran_failed[@]} -gt 0 ] && line+="; FAILED: $(echo $failed_tests)"
    [ ${#missing[@]} -gt 0 ] && line+="; NOT BUILT: ${missing[*]}"
    echo "$line" >&3
}

SUMMARY_FILE=$(mktemp "$ROOT/tmp/build_capture_tests.XXXXXX")
for name in "${SELECTED[@]}"; do
    dir=$ROOT/$name
    echo
    echo "================ $name ($ARCH, $COMPILER${ACC_FLAGS:+, acc flags: $ACC_FLAGS}${SCHEMES:+, schemes $SCHEMES}${COMPILE_FLAGS_FILE:+, flags: $COMPILE_FLAGS_FILE}${RANKS:+, ranks $RANKS}${CAPTURE_DIR:+, data: $CAPTURE_DIR}${SCHEME_ROOT:+, schemes: $SCHEME_ROOT}) ================"
    if [ ! -f "$dir/CMakeLists.txt" ]; then
        echo "No CMakeLists.txt in $dir -- skipped"
        echo "$name: SKIPPED (no CMakeLists.txt)" >> "$SUMMARY_FILE"
        continue
    fi
    mkdir -p "$dir/$BUILD_NAME"
    log=$dir/$BUILD_NAME/build_capture_tests.log
    run_one "$name" 3>>"$SUMMARY_FILE" 2>&1 | tee "$log"
    echo "(log: $log)"
done

echo
echo "================ Summary ($ARCH) ================"
cat "$SUMMARY_FILE"
rm -f "$SUMMARY_FILE"

if [ "$ARCH" = gpu ]; then
    # Combined status over every directory with a GPU replay so far (not
    # just this run's --tests), regenerated each time.
    ROWS=$(cat "$ROOT"/capture_*/build_gpu/gpu_kernels.txt 2>/dev/null | sort -k2,2 -k1,1)
    {
        echo "# Scheme GPU status from the capture replays (NV_ACC_NOTIFY kernel launches),"
        echo "# regenerated $(date '+%Y-%m-%d %H:%M') by $0."
        echo "# ON-GPU: the scheme's own source launched GPU kernels; CALLEE-GPU: kernels"
        echo "# launched only from routines it calls (scheme not GPU-enabled itself);"
        echo "# CPU-ONLY: built with -DOPENACC=ON but no"
        echo "# kernel launched (not GPU-enabled); NOT-BUILT: driver did not compile;"
        echo "# FAILED: replay failed (status unknown)."
        { echo "directory scheme status own launches routines"; echo "$ROWS"; } | column -t
    } > "$GPU_STATUS"
    # Print only this run's directories, from this run's build directory
    # (--build-name), not the default one the combined status above reads.
    echo
    echo "================ GPU status (this run: $BUILD_NAME) ================"
    {
        echo "directory scheme status own launches routines"
        for name in "${SELECTED[@]}"; do
            f=$ROOT/$name/$BUILD_NAME/gpu_kernels.txt
            [ -f "$f" ] && [ -f "$ROOT/$name/CMakeLists.txt" ] && cat "$f"
        done
    } | column -t
    echo
    echo "Combined status of every directory replayed on the GPU so far:"
    echo "  $GPU_STATUS"
fi
