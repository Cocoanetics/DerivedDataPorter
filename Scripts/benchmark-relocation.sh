#!/bin/zsh
# usage: benchmark-relocation.sh --worktree <A> --scratch <A's scratch> --work <empty folder>
#                                [--porter <ddporter>]... [--runs <n>] [--head <commit>]
#                                [--build] [--keep]
#
# Benchmarks `ddporter relocate` on a copy of a real seed. The seed (a worktree and its SwiftPM
# scratch folder) is only read: it must be idle while the script runs. Everything else happens
# below --work, which is removed at the end unless --keep is given.
#
# 1. The worktree is cloned (cp -c) to a path below --work of the same length and depth, and the
#    scratch is relocated there with the first --porter, so that the copy is a seed of its own.
# 2. For each --porter (pass a build from before a change and one from after it, both
#    `swift build -c release`) and each run: the copy is relocated to a second set of
#    equal-length paths without an index, then the index is prepared, then relocated with it.
#    Each relocation runs under /usr/bin/time -l, into a fresh destination.
# 3. With --build, `swift build --build-tests` runs in each destination afterwards (BUILD_ARGUMENTS
#    replaces those options; build the seed the same way first, and in the same environment) and
#    the sources it compiles are counted: a relocation that keeps the build incremental compiles
#    few or none. A build can also read the repository, as MissionControl's build number does:
#    each copy has a repository of its own at --head, the commit the seed was built at if its
#    worktree moved on since.
#
# A seed of MissionControl is built with BUILD_ARGUMENTS="--build-tests --build-system swiftbuild
# --jobs 2", in the environment of BuildGate.buildToolEnvironment(): with DL=<builds root>/
# .deployment-libraries/macos-26.0, PATH begins with /opt/homebrew/bin:/usr/local/bin,
# LIBRARY_PATH with $DL/lib:/opt/homebrew/lib, CPATH with $DL/include:/opt/homebrew/include and
# PKG_CONFIG_PATH with $DL/lib/pkgconfig:/opt/homebrew/lib/pkgconfig, MC_DEPLOYMENT_LIBRARIES=$DL
# and SWT_SF_SYMBOLS_ENABLED=0. Without them pkg-config gives the build other include folders,
# and every target that links zstd or xz is compiled again. The module step reads them too.
# The folder in .deployment-libraries has the name of the deployment target the seed was built for,
# which changes: look for the one its task-store.msgpack names. That plan also names the folder
# above the worktree. The copies here are below another one, so if a build compiles everything,
# relocate the seed with --from-other and --to-other for that folder in the first relocation.
#
# Each --porter is labelled with its position, 1-ddporter, 2-ddporter, and listed below the table.
# Prints one table: wall time, the phases of the CLI's timing line, peak memory, leftovers,
# patched and indexed files, and the status and compiled files of the following build.
# A failed following build is reported as failed, never as an incremental build; all measurements
# are printed before the script exits non-zero. Use --keep to retain its build logs.
set -euo pipefail
zmodload zsh/datetime

porters=()
runs=1
build=0
keep=0
while (( $# )); do
    case $1 in
        --worktree) worktree=${2:A}; shift 2 ;;
        --scratch) scratch=${2:A}; shift 2 ;;
        --work) work=${2:A}; shift 2 ;;
        --porter) porters+=(${2:A}); shift 2 ;;
        --runs) runs=$2; shift 2 ;;
        --head) head=$2; shift 2 ;;
        --build) build=1; shift ;;
        --keep) keep=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
: ${worktree:?--worktree is required} ${scratch:?--scratch is required} ${work:?--work is required}
(( ${#porters} )) || porters=("$(dirname "$0")/../.build/release/ddporter")
for porter in $porters; do [[ -x $porter ]] || { echo "not executable: $porter" >&2; exit 2; }; done
[[ -e $work ]] && [[ -n "$(ls -A "$work")" ]] && { echo "$work must be empty" >&2; exit 2; }
mkdir -p "$work"
(( keep )) || trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT

# A path below $work as long and as deep as $1, ending in the same name, the folders between
# filled with the letter $2. Paths are replaced inside binary files, so lengths must match, and
# JSON writes each "/" as "\/", so depths must match as well. File lists write each space as
# "\ ", so the folders between get as many spaces as the original has before its name.
equal_path() {
    local original=$1 letter=$2 name=${1:t}
    local depth=${#${(s:/:)original}} base_depth=${#${(s:/:)work}}
    local between=$(( depth - base_depth - 1 ))
    local room=$(( ${#original} - ${#work} - ${#name} - between - 1 ))
    local spaces=$(( ${#${original:h}} - ${#${${original:h}// /}} - ${#work} + ${#${work// /}} ))
    if (( between < 1 || room < between )); then
        echo "cannot place $original below $work at equal length and depth; use a shorter --work" >&2
        exit 2
    fi
    local result=$work i
    for (( i = 1; i <= between; i++ )); do
        local size=$(( room / between + (i <= room % between ? 1 : 0) ))
        local folder=$(printf "%$(( size - 1 ))s" "" | tr " " x)$letter
        # Between two letters, so that no folder begins or ends with a space.
        local blank=$(( size - 2 < spaces ? size - 2 : spaces ))
        if (( blank > 0 )); then
            folder[2,blank+1]=$(printf "%${blank}s" "")
            spaces=$(( spaces - blank ))
        fi
        result+=/$folder
    done
    if (( spaces != 0 )); then
        echo "cannot place $original below $work with as many spaces; use another --work" >&2
        exit 2
    fi
    echo "$result/$name"
}

# A worktree's .git file, and a submodule's, names metadata outside the checkout: a relocation
# refreshes git's index there. Copies drop them so that nothing of the seed's repository is
# written. The copy of the seed gets a repository of its own instead, which shares the seed's
# objects and stands at --head with that commit's files in its index; copies of it take it along.
copy_checkout() {
    if (( inside )); then
        rsync -a --exclude "/${scratch#$worktree/}" "$1/" "$2/"
    else
        cp -cR "$1" "$2"
    fi
    find "$2" -name .git -type f -delete
    if [[ -e $2/.git ]] || ! git -C "$1" rev-parse -q --verify HEAD > /dev/null 2>&1; then return; fi
    local commit=$(git -C "$1" rev-parse "${head:-HEAD}^{commit}")
    git clone -q --shared --no-checkout "$(git -C "$1" rev-parse --path-format=absolute --git-common-dir)" \
        "$2/.git-copy"
    mv "$2/.git-copy/.git" "$2/.git" && rmdir "$2/.git-copy"
    git -C "$2" update-ref --no-deref HEAD "$commit"
    git -C "$2" read-tree HEAD
}

inside=0
[[ $scratch == $worktree/* ]] && inside=1
place() {  # worktree and scratch paths for slot letter $1, one per line: paths may hold spaces
    local tree=$(equal_path "$worktree" "$1")
    if (( inside )); then
        printf "%s\n" "$tree" "$tree${scratch#$worktree}"
    else
        printf "%s\n" "$tree" "$(equal_path "$scratch" "$1")"
    fi
}

seed=("${(@f)$(place s)}")
echo "== seed copy: ${seed[1]}"
mkdir -p "${seed[1]:h}"
# Only the checkout is copied; a scratch inside it comes from the relocation.
copy_checkout "$worktree" "${seed[1]}"
mkdir -p "${seed[2]:h}"
${porters[1]} relocate --from-worktree "$worktree" --to-worktree "${seed[1]}" \
    --from-scratch-path "$scratch" --to-scratch-path "${seed[2]}" > "$work/seed.log"
grep -E '^(total|leftovers)' "$work/seed.log"

results=()
failed=0
for (( number = 1; number <= ${#porters}; number++ )); do
    porter=${porters[number]}
    # Builds are usually all named ddporter: the position keeps their indexes and logs apart.
    label=$number-${porter:t}
    for (( run = 1; run <= runs; run++ )); do
        for mode in none index; do
            dest=("${(@f)$(place d)}")
            chmod -R u+w "${dest[1]}" 2>/dev/null || true
            rm -rf "${dest[1]}" "${dest[2]}"
            mkdir -p "${dest[1]:h}"
            copy_checkout "${seed[1]}" "${dest[1]}"
            mkdir -p "${dest[2]:h}"
            arguments=(--from-worktree "${seed[1]}" --to-worktree "${dest[1]}"
                --from-scratch-path "${seed[2]}" --to-scratch-path "${dest[2]}")
            index="$work/$label.index"
            if [[ $mode == index && ! -e $index ]]; then
                started=$EPOCHREALTIME
                $porter relocate $arguments --scan-index "$index" --prepare-index-only
                printf "index for %s prepared in %.1f s\n" "$label" $(( EPOCHREALTIME - started ))
            fi
            [[ $mode == index ]] && arguments+=(--scan-index "$index")
            log="$work/$label-$mode-$run.log"
            /usr/bin/time -l $porter relocate $arguments > "$log" 2> "$log.time"
            compiled=-
            build_status=skipped
            if (( build )); then
                # Swift Build names no compiled file in its output. The compiler leaves an object file
                # alone that comes out as it was, but writes a source's diagnostics every time: count
                # those that stand beside an object file.
                touch "$log.built"
                if (cd "${dest[1]}" && swift build ${=BUILD_ARGUMENTS---build-tests} --scratch-path "${dest[2]}" \
                    > "$log.build" 2>&1); then
                    build_status=passed
                    # Both Swift Build and the native SwiftPM build system write diagnostics beside
                    # object files. Module and dependency-scan diagnostics have no object beside them.
                    compiled=$(find "${dest[2]}" -name '*.dia' -newer "$log.built" -print0 \
                        | while IFS= read -r -d '' dia; do
                            if [[ -e ${dia%.dia}.o || -e ${dia%.dia}.swift.o ]]; then echo; fi
                        done | wc -l | tr -d ' ')
                else
                    build_status=failed
                    compiled=-
                    failed=1
                    echo "following build failed: $log.build (use --keep to retain logs)" >&2
                fi
            fi
            wall=$(awk '/ real /{print $1}' "$log.time")
            rss=$(awk '/maximum resident set size/{printf "%.2f", $1 / 1073741824}' "$log.time")
            leftovers=$(awk '/^leftovers/{print $2}' "$log")
            timing=$(sed -n 's/^timing *//p' "$log")
            scan=$(sed -n 's/^scan: //p' "$log")
            results+=("$label|$mode|$run|$wall|$rss|$leftovers|$compiled|$scan|$timing|$build_status")
        done
    done
done

echo
for (( number = 1; number <= ${#porters}; number++ )); do echo "$number-${porters[number]:t}: ${porters[number]}"; done
echo
echo "| ddporter | index | run | wall s | peak RSS GB | leftovers | build after | compiled after | scan |"
echo "|---|---|---|---:|---:|---:|---|---:|---|"
for line in $results; do
    fields=("${(@s:|:)line}")
    echo "| ${fields[1]} | ${fields[2]} | ${fields[3]} | ${fields[4]} | ${fields[5]} | ${fields[6]} | ${fields[10]} | ${fields[7]} | ${fields[8]} |"
done
echo
echo "Phases (ms):"
for line in $results; do
    fields=("${(@s:|:)line}")
    echo "  ${fields[1]} ${fields[2]} #${fields[3]}: ${fields[9]}"
done

exit $failed
