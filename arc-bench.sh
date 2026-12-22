#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# Arc Benchmark - storage (hdparm, fio), CPU (openssl) and GPU (ffmpeg via
# VCRT) performance, scored so results are comparable between machines.
#
# One script, two front ends:
#
#   - Run it from a terminal with no arguments and it asks the same questions
#     it always has, then prints the results and offers to submit them.
#   - Run it with flags and it is non-interactive: every choice is an option,
#     progress goes to stdout as it happens, and --json writes the results in
#     machine-readable form. This is how Arc Control drives it, and it is also
#     the way to script a run.
#
# The two modes share every test and, critically, every scoring constant, so a
# score from the UI is comparable with one from the terminal and with the
# entries in the public score database.
#
# Interactive mode is chosen only when stdin is a TTY and no options were
# given: a piped or redirected run can not answer a prompt, and a prompt that
# goes unanswered there would hang the run rather than fail it.

VERSION="1.9.26"

# cpu_display_name() - trim vendor boilerplate out of a CPU model name.
#
# /proc/cpuinfo gives the marketing string, not a useful one: "12th Gen
# Intel(R) Core(TM) i5-1235U" and "AMD Ryzen(tm) 7 5825U with Radeon(tm)
# Graphics" spend most of their length on trademark marks, a generation the
# part number already encodes, and a clock speed that is not part of the model.
#
# This mirrors bench_display_name() in arc-web's scores.php, which is where the
# canonical version lives: the score database cleans names the same way, so one
# chip spelled differently by two kernels does not become two entries, and the
# name shown here matches the name shown there. Keep the two in step - if a
# case is added to that function, add it here.
#
# Inlined rather than sourced from a lib. Arc Control ships cpuname.lib.sh for
# its own panels, but this script is also downloaded on its own to /root and
# run from a terminal, where no lib sits beside it; a fallback for that case is
# how "Intel(R) Xeon(R) D-1581" reached the score database with its marks still
# attached.
#
# The (R) and glyph rules are spelled as alternations, not the shorter [RTM] /
# [®™©] classes: busybox sed matches bytes, not characters, so a class over
# multibyte glyphs strips their shared 0xc2 lead byte and corrupts unrelated
# text that happens to use it - "45°C" comes out as an invalid sequence.
cpu_display_name() {
    _cdn_out="$(printf '%s' "$1" | sed -E \
        -e 's/[0-9]+(st|nd|rd|th)[[:space:]]+Gen(eration)?[[:space:]]*//Ig' \
        -e 's/\((R|TM|C)\)//Ig' \
        -e 's/®|™|©//g' \
        -e 's/[[:space:]]*@[[:space:]]*[0-9.]+[[:space:]]*[GM]Hz//Ig' \
        -e 's/[[:space:]]+([0-9]+|two|three|four|six|eight|ten|twelve|sixteen)[- ]core//Ig' \
        -e 's/[[:space:]]+(with|w\/)[[:space:]]+.*$//I' \
        -e 's/[[:space:]]+(CPU|Processor|APU)([[:space:]]|$)/\2/Ig' \
        -e 's/[[:space:]]+/ /g' \
        -e 's/^[[:space:]]+|[[:space:]]+$//g')"
    # A name that cleaned away to nothing means the patterns ate something they
    # should not have; showing the raw string beats showing an empty field.
    if [ -z "${_cdn_out}" ]; then
        printf '%s' "$1"
    else
        printf '%s' "${_cdn_out}"
    fi
}

# CPU scoring. These constants are the calibration: changing any of them makes
# new scores incomparable with every score already in the database.
#   score = (raw / CPU_CAL)^CPU_EXP * CPU_REF^(1 - CPU_EXP)
# sha512, not sha256: SHA-NI accelerates sha256 on newer chips but not sha512.
# The exponent compresses the top of the range; a plain divisor fitted to NAS
# hardware overshoots a fast desktop chip by ~37%.
HASH_SECONDS=1
CPU_CAL=204
CPU_EXP=0.89
CPU_REF=390

# Multi-core damping, normalised to 1.0 at one thread:
#   efficiency(t) = 1 / (1 + (t / MT_DIV)^MT_EXP)
# Gentler than measured efficiency because CPU_EXP already compresses the top;
# fitting the damper on its own double-counts and puts wide CPUs ~33% low.
MT_DIV=105
MT_EXP=1.35

# The test video, from the commit that added it rather than from main, and
# taken only with this checksum: ffmpeg parses it as root, so a file swapped on
# the branch or on the way must never reach it. A new video moves both lines.
BENCH_VIDEO_URL="https://github.com/AuxXxilium/arc-utils/raw/fcf3b91896fdcb5f6384a5c6a13406a09e114af1/bench/bench.mp4"
BENCH_VIDEO_SHA256="f78f39603e6774907f2faafabf26a667f4a6fc31769ec304a8a8f7c62d280508"
SUBMIT_URL="https://arc.auxxxilium.tech/bench"
FFMPEG_BIN="/var/packages/vcrt/target/bin/ffmpeg"

STORAGE_BENCH="yes"
CPU_BENCH="yes"
GPU_BENCH="yes"
VOLUME="/volume1"
JSON_OUT=""
SUBMIT="no"
# Set when this system cannot time a benchmark correctly: the results are
# shown with a warning and never submitted.
BENCH_INVALID=""
USERNAME="Anonymous"

# Interactive unless told otherwise. Resolved after parsing: passing any option
# means the caller has already made its choices, so prompting would be wrong.
INTERACTIVE=""

usage() {
    cat <<EOF
Arc Benchmark $VERSION

Usage: $0 [options]

Run with no options from a terminal to be asked what to test. With any option
the run is non-interactive and every choice has to be given as a flag.

  --volume PATH     Volume to test (default: /volume1)
  --no-storage      Skip the storage benchmark
  --no-cpu          Skip the CPU benchmark
  --no-gpu          Skip the GPU benchmark
  --submit          Submit results to the Arc score database
  --username NAME   Name to submit under (default: Anonymous)
  --json PATH       Write results as JSON to PATH
  --interactive     Ask, even though options were given
  --batch           Never ask, even on a terminal
  --list-gpus       Print detected GPUs as slot|vendor|model and exit
  --version         Print the benchmark version and exit
EOF
}

# Whether any option was given at all. An argument-less run on a terminal is
# the interactive case; anything else is a caller that has already decided.
_had_args="no"
[ $# -gt 0 ] && _had_args="yes"

while [ $# -gt 0 ]; do
    case "$1" in
        --volume)      VOLUME="$2"; VOLUME_SET="yes"; shift 2 ;;
        --no-storage)  STORAGE_BENCH="no"; STORAGE_SET="yes"; shift ;;
        --no-cpu)      CPU_BENCH="no"; CPU_SET="yes"; shift ;;
        --no-gpu)      GPU_BENCH="no"; GPU_SET="yes"; shift ;;
        --submit)      SUBMIT="yes"; shift ;;
        --username)    USERNAME="$2"; shift 2 ;;
        --json)        JSON_OUT="$2"; shift 2 ;;
        --interactive) INTERACTIVE="yes"; shift ;;
        --batch)       INTERACTIVE="no"; shift ;;
        --list-gpus)   LIST_GPUS_ONLY="yes"; shift ;;
        --version)     printf '%s\n' "$VERSION"; exit 0 ;;
        -h|--help)     usage; exit 0 ;;
        *)             printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

# Ignis has a benchmark of its own (System > Monitor > Benchmark, ignis-bench)
# with what it needs; this script is made for DSM. A run on Ignis's host fell
# back to the bash loop and sent its scores to the board (1.9.25).
if [ -r /etc/ignis-version ] && [ "${LIST_GPUS_ONLY:-}" != "yes" ]; then
    printf 'This is Ignis: use its own benchmark instead (System > Monitor > Benchmark).\n' >&2
    exit 1
fi

# Prompting needs a terminal to prompt at: without one `read` returns
# immediately at EOF, and the run would take every default in silence while
# looking like it had asked. A caller that wants questions on a pipe has to
# say so with --interactive.
if [ -z "$INTERACTIVE" ]; then
    if [ "$_had_args" = "no" ] && [ -t 0 ]; then
        INTERACTIVE="yes"
    else
        INTERACTIVE="no"
    fi
fi

VOLUME="/${VOLUME#/}"

# ---------------------------------------------------------------- JSON output

# Results accumulate as "section<TAB>label<TAB>value" lines and are turned into
# JSON at the end. Sections are emitted as ordered lists of rows rather than
# objects because labels repeat - the storage section reports "IOPS" twice, once
# for random read and once for random write, and as object keys the second would
# silently replace the first.
RESULT_ROWS=""

add_row() {
    RESULT_ROWS="${RESULT_ROWS}${1}	${2}	${3}
"
}

# Escapes a value for use inside a JSON string, newlines included: a curl error
# body is typically multi-line, and a raw newline inside a string is invalid
# JSON, which would make the whole results file unreadable to the caller.
json_escape() {
    printf '%s' "$1" | tr -d '\r' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
        -e 's/\t/\\t/g' |
        awk '{ printf "%s%s", sep, $0; sep = "\\n" } END { printf "" }'
}

write_json() {
    [ -n "$JSON_OUT" ] || return 0
    # Written to a temporary file and renamed, because the caller polls this
    # file every couple of seconds while the run is in progress: writing in
    # place would let a poll catch it truncated, mid-rewrite. rename is atomic
    # within a filesystem, so a reader sees either the old file or the new one.
    {
        printf '{\n'
        printf '  "version": "%s",\n' "$(json_escape "$VERSION")"
        printf '  "submitted": %s,\n' "$([ "$SUBMITTED" = "yes" ] && echo true || echo false)"
        [ -n "$SUBMIT_ERROR" ] && printf '  "submitError": "%s",\n' "$(json_escape "$SUBMIT_ERROR")"
        printf '  "results": [\n'
        printf '%s' "$RESULT_ROWS" | awk -F'\t' '
            function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
            NF < 3 { next }
            {
                if ($1 != section) {
                    if (section != "") printf "\n      ]\n    },\n"
                    printf "    {\n      \"section\": \"%s\",\n      \"rows\": [", esc($1)
                    section = $1; first = 1
                }
                printf "%s\n        {\"label\": \"%s\", \"value\": \"%s\"}", (first ? "" : ","), esc($2), esc($3)
                first = 0
            }
            END { if (section != "") printf "\n      ]\n    }\n" }
        '
        printf '  ]\n}\n'
    } > "${JSON_OUT}.tmp" && mv -f "${JSON_OUT}.tmp" "$JSON_OUT"
}

# ------------------------------------------------------------- GPU detection

# Normalise a vendor string (or PCI vendor id) to NVIDIA / Intel / AMD.
# Prints nothing and returns 1 for anything else.
normalize_gpu_vendor() {
    case "$1" in
        *NVIDIA*|*nVidia*|*nvidia*|0x10de|10de) printf "NVIDIA" ;;
        *Intel*|*intel*|0x8086|8086)            printf "Intel" ;;
        *AMD*|*amd*|*"Advanced Micro Devices"*|*ATI*|*ati*|0x1002|1002|0x1022|1022) printf "AMD" ;;
        *) return 1 ;;
    esac
}

# Strip the vendor prefix and the trailing "(rev xx)" from an lspci device name.
#
# The trademark marks go too, the way cpu_display_name() removes them from a
# CPU name: integrated graphics inherit the CPU's marketing string, so lspci
# reports names like "Xeon(R) E3-1200 v6/7th Gen Core Processor Integrated
# Graphics" and the marks would otherwise reach the score database. Spelled as
# an alternation rather than [RTM] or [®™©] for the same reason as there -
# busybox sed matches bytes, and a class over multibyte glyphs corrupts any
# other text sharing their 0xc2 lead byte.
clean_gpu_model() {
    printf "%s" "$1" | sed -E -e 's/.*\[AMD\/ATI\] //' \
                              -e 's/.*Advanced Micro Devices[^]]*, Inc\.[[:space:]]*//' \
                              -e 's/.*NVIDIA Corporation[[:space:]]*//' \
                              -e 's/.*Intel Corporation[[:space:]]*//' \
                              -e 's/\((R|TM|C)\)//Ig' \
                              -e 's/®|™|©//g' \
                              -e 's/ \(rev[^)]*\)//' \
                              -e 's/[[:space:]]+/ /g' | xargs
}

# List every GPU as "<pci_slot>|<vendor>|<model>", one per line, deduplicated.
#
# No PCI class filter is used in pass 2: some boards expose GPUs under
# unexpected classes, so sysfs is the primary source (its class codes are
# authoritative and it works without lspci), lspci enriches the model names and
# catches devices sysfs does not expose, and DRM render nodes are scanned last
# so a GPU with a bound driver is found even if both earlier passes missed it.
list_gpus() {
    {
        local dev slot class vendor_id vendor model name line

        for dev in /sys/bus/pci/devices/*; do
            [ -d "$dev" ] || continue
            slot="${dev##*/}"
            class=$(cat "$dev/class" 2>/dev/null)
            # Class 0x03xxxx is the display controller base class; accept every
            # subclass (VGA, 3D, display, and anything vendors invent later).
            [ "${class:0:4}" = "0x03" ] || continue
            vendor_id=$(cat "$dev/vendor" 2>/dev/null)
            vendor=$(normalize_gpu_vendor "$vendor_id") || continue
            model=""
            if command -v lspci >/dev/null 2>&1; then
                name=$(lspci -s "$slot" 2>/dev/null | head -1)
                name="${name#* }"
                name="${name#*: }"
                model=$(clean_gpu_model "$name")
            fi
            printf "%s|%s|%s\n" "$slot" "$vendor" "$model"
        done

        if command -v lspci >/dev/null 2>&1; then
            while IFS= read -r line; do
                [ -z "$line" ] && continue
                slot="${line%% *}"
                name="${line#* }"
                case "$name" in
                    VGA*|3D*|Display*) ;;
                    *) continue ;;
                esac
                name="${name#*: }"
                vendor=$(normalize_gpu_vendor "$name") || continue
                case "$slot" in
                    *:*:*) ;;
                    *) slot="0000:${slot}" ;;
                esac
                printf "%s|%s|%s\n" "$slot" "$vendor" "$(clean_gpu_model "$name")"
            done < <(lspci 2>/dev/null)
        fi

        for dev in /dev/dri/renderD*; do
            [ -e "$dev" ] || continue
            local pci_path
            pci_path=$(readlink -f "/sys/class/drm/${dev##*/}/device" 2>/dev/null)
            [ -n "$pci_path" ] && [ -r "$pci_path/vendor" ] || continue
            slot="${pci_path##*/}"
            vendor=$(normalize_gpu_vendor "$(cat "$pci_path/vendor" 2>/dev/null)") || continue
            model=""
            if command -v lspci >/dev/null 2>&1; then
                name=$(lspci -s "$slot" 2>/dev/null | head -1)
                name="${name#* }"
                name="${name#*: }"
                model=$(clean_gpu_model "$name")
            fi
            printf "%s|%s|%s\n" "$slot" "$vendor" "$model"
        done
    } | awk -F'|' '
        # One entry per PCI slot, keeping whichever pass produced the most
        # descriptive model name.
        !($1 in line) || length($3) > length(model[$1]) { line[$1] = $0; model[$1] = $3 }
        END { for (slot in line) print line[slot] }
    ' | sort -t'|' -k1,1
}

if [ "${LIST_GPUS_ONLY:-no}" = "yes" ]; then
    list_gpus
    exit 0
fi

# ------------------------------------------------------------- interactive

# Ask a yes/no question, defaulting to yes. Anything starting with n or N is a
# no; an empty answer, and anything else, is the default.
ask_yes_no() {
    local prompt="$1" answer
    read -r -p "$prompt" answer
    case "$answer" in
        [nN]*) return 1 ;;
        *)     return 0 ;;
    esac
}

# The questions the terminal run has always asked, in the order it asked them.
#
# Each answer lands in the same variable the flags set, so everything below
# this point is identical for both modes - the prompts are a front end onto
# the options, not a second code path with its own behaviour to drift.
run_prompts() {
    printf "This script will check your storage (hdparm, fio), CPU (openssl) and GPU\n"
    printf "(ffmpeg via VCRT) performance. Use at your own risk.\n\n"

    if [ "${STORAGE_SET:-no}" != "yes" ]; then
        if ask_yes_no "Run storage benchmark (y or n to skip) [default: y]: "; then
            if [ "${VOLUME_SET:-no}" != "yes" ]; then
                local input
                read -r -p "Enter volume path [default: $VOLUME]: " input
                [ -n "$input" ] && VOLUME="/${input#/}"
            fi
        else
            STORAGE_BENCH="no"
        fi
    fi

    if [ "${CPU_SET:-no}" != "yes" ]; then
        ask_yes_no "Run CPU benchmark (y or n to skip) [default: y]: " || CPU_BENCH="no"
    fi

    [ "${GPU_SET:-no}" = "yes" ] && return

    # The GPU question is only worth asking when there is a GPU to test and
    # something to test it with, so the answer is decided rather than asked in
    # every other case.
    local gpus=() gpu slot vendor model usable=0
    while IFS= read -r gpu; do
        [ -n "$gpu" ] && gpus+=("$gpu")
    done < <(list_gpus)

    if [ ${#gpus[@]} -eq 0 ]; then
        printf "No compatible GPU detected.\n"
        GPU_BENCH="no"
        return
    fi

    if ! command -v "$FFMPEG_BIN" >/dev/null 2>&1; then
        printf "Compatible GPU detected but VCRT not found.\n"
        GPU_BENCH="no"
        return
    fi

    # NVIDIA without nvidia-smi cannot be benchmarked, but only skip the
    # question when that leaves nothing else to test: with several cards the
    # remaining ones are still worth a run.
    for gpu in "${gpus[@]}"; do
        IFS='|' read -r slot vendor model <<< "$gpu"
        if [ "$vendor" = "NVIDIA" ] && ! command -v nvidia-smi >/dev/null 2>&1; then
            printf "NVIDIA GPU detected (%s) but nvidia-smi is not available. It will be skipped.\n" "${model:-GPU}"
            continue
        fi
        usable=$((usable + 1))
    done

    if [ "$usable" -eq 0 ]; then
        GPU_BENCH="no"
        return
    fi

    if [ ${#gpus[@]} -gt 1 ]; then
        printf "%d compatible GPUs detected and VCRT found:\n" "${#gpus[@]}"
        for gpu in "${gpus[@]}"; do
            IFS='|' read -r slot vendor model <<< "$gpu"
            printf "  %s %s\n" "$vendor" "${model:-GPU}"
        done
    else
        printf "Compatible GPU detected and VCRT found.\n"
    fi

    ask_yes_no "Run GPU benchmark (y or n to skip) [default: y]: " || GPU_BENCH="no"
}

# Offer to submit, after the results have been printed. Asked at the end
# rather than up front because the answer depends on what the run produced.
prompt_submit() {
    local answer input
    [ -n "$BENCH_INVALID" ] && return
    [ "$SUBMIT" = "yes" ] && return
    if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
        printf "\nNo upload possible (jq and curl are required).\n"
        return
    fi

    printf "\nNote: Submitted results are posted to the Discord Benchmark channel and\n"
    printf "the CPU/GPU scores are also added to the public score database at\n"
    printf "https://arc.xpenology.tech/scores (no username or hostname is stored).\n\n"

    read -r -p "Do you want to send the results to Discord Benchmark channel? (y/n): " answer
    case "$answer" in
        [yY]*) ;;
        *) printf "Results not sent.\n"; return ;;
    esac

    read -r -p "Enter your username: " input
    [ -n "$input" ] && USERNAME="$input"
    SUBMIT="yes"
}

# Resolve the DRM render node (/dev/dri/renderD*) belonging to a PCI slot.
render_node_for_slot() {
    local slot="$1" node pci_path

    # lspci prints "00:02.0"; sysfs uses the full "0000:00:02.0" domain form.
    case "$slot" in
        *:*:*) ;;
        *) slot="0000:${slot}" ;;
    esac

    for node in /dev/dri/renderD*; do
        [ -e "$node" ] || continue
        pci_path=$(readlink -f "/sys/class/drm/${node##*/}/device" 2>/dev/null)
        [ "${pci_path##*/}" = "$slot" ] && printf "%s" "$node" && return 0
    done
    return 1
}

# Any render node not claimed by a specific slot, used as a last resort.
any_render_node() {
    local node
    for node in /dev/dri/renderD*; do
        [ -e "$node" ] && printf "%s" "$node" && return 0
    done
    return 1
}

# ------------------------------------------------------------------- storage

run_fio_test() {
    local test_name=$1 rw_mode=$2 blocksize=$3 iodepth=$4 direct_flag=$5

    printf "Running %s...\n" "$test_name" >&2

    fio --name=TEST --filename="$VOLUME/fio-tempfile.dat" \
        --rw="$rw_mode" --size=16M --blocksize="$blocksize" \
        --ioengine=libaio --fsync=0 --iodepth="$iodepth" --direct="$direct_flag" --numjobs="4" \
        --group_reporting 2>/dev/null
    rm -f "$VOLUME/fio-tempfile.dat" 2>/dev/null
}

# Pull "<label>\t<value>" rows out of one fio run's output.
#
# Everything here is POSIX awk - two-argument match() plus RSTART/RLENGTH, and
# substr() to pick a number and its unit apart. gawk's three-argument match()
# reads better but is a gawk extension, and on the busybox awk a DSM box may
# provide it is a syntax error: the whole storage section would come back empty
# while the run still reported success.
fio_summary() {
    local output="$1" test_type=$2
    printf '%s' "$output" | awk -v test_type="$test_type" '
        # Split a matched "123.4MiB/s" token into value and unit, and normalise
        # it to MiB/s.
        function format_speed(tok,   val, unit, i, c) {
            i = 1
            while (i <= length(tok)) {
                c = substr(tok, i, 1)
                if (c !~ /[0-9.]/) break
                i++
            }
            val = substr(tok, 1, i - 1) + 0
            unit = substr(tok, i)
            if (unit ~ /^Gi?B/) val *= 1024
            else if (unit ~ /^Ki?B/) val /= 1024
            # A bare "B/s" is bytes, not mebibytes: without this the 900 B/s
            # that fio reports on a struggling device would be shown as the
            # 900 MiB/s of a fast NVMe.
            else if (unit ~ /^B/) val /= 1048576
            # Sub-1 MiB/s rounds to "0 MiB/s" at this precision, which reads as
            # a failed test rather than a slow one.
            if (val > 0 && val < 10) return sprintf("%.2f MiB/s", val)
            return sprintf("%.0f MiB/s", val)
        }
        function format_iops_token(s,   num) {
            if (s == "") return "0"
            gsub(/,/, "", s)
            if (s ~ /[kK]$/) num = (substr(s, 1, length(s)-1) + 0) * 1000
            else if (s ~ /[mM]$/) num = (substr(s, 1, length(s)-1) + 0) * 1000000
            else num = s + 0
            # One decimal place, because truncating to whole thousands turned
            # 1500 IOPS into "1k" - a third of the figure lost on a number the
            # results card exists to report.
            if (num >= 1000) return sprintf("%.1fk", num/1000)
            return int(num)
        }
        # The bandwidth token following "bw=" or "BW=". The unit prefix is
        # optional: fio drops to a plain "bw=900B/s" on a very slow or heavily
        # contended device, and requiring G/M/K there lost the whole row rather
        # than reporting the low number it was trying to report.
        function bw_token(line,   rest) {
            if (!match(line, /[bB][wW]=[0-9.]+[GMK]?i?B\/s/)) return ""
            rest = substr(line, RSTART, RLENGTH)
            return substr(rest, index(rest, "=") + 1)
        }
        # The IOPS token following "IOPS=".
        function iops_token(line,   rest) {
            if (!match(line, /IOPS=[0-9.]+[kKmM]?/)) return ""
            rest = substr(line, RSTART, RLENGTH)
            return substr(rest, index(rest, "=") + 1)
        }
        BEGIN { found = 0 }
        found { next }
        test_type == "read" && /READ: bw=/ {
            t = bw_token($0)
            if (t != "") { printf "Sequential Read\t%s\n", format_speed(t); found = 1 }
        }
        test_type == "write" && /WRITE: bw=/ {
            t = bw_token($0)
            if (t != "") { printf "Sequential Write\t%s\n", format_speed(t); found = 1 }
        }
        test_type == "randread" && /read: IOPS=/ {
            t = bw_token($0); i = iops_token($0)
            if (t != "") { printf "Random Read\t%s\nIOPS\t%s\n", format_speed(t), format_iops_token(i); found = 1 }
        }
        test_type == "randwrite" && /write: IOPS=/ {
            t = bw_token($0); i = iops_token($0)
            if (t != "") { printf "Random Write\t%s\nIOPS\t%s\n", format_speed(t), format_iops_token(i); found = 1 }
        }
    '
}

run_storage_test() {
    local device speed hdparm_output

    device=$(df "$VOLUME" 2>/dev/null | awk 'NR==2 {print $1}')
    if [ -z "$device" ]; then
        add_row "Direct Storage Test Result" "Error" "Could not find the device for $VOLUME"
        return
    fi

    if command -v hdparm >/dev/null 2>&1; then
        printf "Running Direct Storage Test...\n"
        hdparm_output=$(hdparm -t "$device" 2>&1)
        # sed rather than `grep -oP ... \K ... (?=...)`: -P is a GNU extension
        # and busybox grep does not have it, which turns every direct read test
        # on such a box into "failed to read disk speed".
        speed=$(printf '%s' "$hdparm_output" |
            sed -n 's/.*=[[:space:]]*\([0-9.]\{1,\}\)[[:space:]]*MB\/sec.*/\1/p' | head -1)
        if [ -n "$speed" ]; then
            add_row "Direct Storage Test Result" "Read Speed" "${speed} MiB/s"
        else
            add_row "Direct Storage Test Result" "Error" "Failed to read disk speed for $device"
        fi
    else
        add_row "Direct Storage Test Result" "Error" "hdparm is not installed"
    fi

    if ! command -v fio >/dev/null 2>&1; then
        add_row "Storage Test Results" "Error" "fio is not installed"
        return
    fi

    printf "Running Storage Test...\n"
    local iodepth=8 test name mode block direct output line label value
    for test in "Sequential Read:read:16M:1" \
                "Sequential Write:write:16M:1" \
                "Random Read:randread:64k:0" \
                "Random Write:randwrite:64k:1"; do
        IFS=':' read -r name mode block direct <<< "$test"
        # The pause between runs lets the cache settle, so each test measures
        # the device rather than the tail of the previous one.
        sleep 3
        output=$(run_fio_test "$name" "$mode" "$block" "$iodepth" "$direct")
        while IFS=$'\t' read -r label value; do
            [ -n "$label" ] && add_row "Storage Test Results" "$label" "$value"
        done < <(fio_summary "$output" "$mode")
    done
    sleep 3
}

# ----------------------------------------------------------------------- GPU

# Where the video is kept between runs: the user's own cache directory, not
# /tmp. A fixed name in /tmp is one any local account can create first - as a
# file of its own choosing, or as a symlink that root's download would then
# write through. A directory that is not ours, or is a symlink, is not used;
# the video then goes to a fresh private directory for this run only.
bench_file_path() {
    local dir="${XDG_CACHE_HOME:-${HOME:-/root}/.cache}/arc-bench"
    # Checked before chmod, which would follow a symlink to wherever it points.
    mkdir -p -m 700 "$dir" 2>/dev/null
    if [ -L "$dir" ] || [ ! -d "$dir" ] || [ ! -O "$dir" ] || ! chmod 700 "$dir" 2>/dev/null; then
        dir=$(mktemp -d 2>/dev/null) || return 1
    fi
    printf '%s/bench.mp4' "$dir"
}

bench_file_ok() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    [ "$(sha256sum "$1" 2>/dev/null | awk '{print $1}')" = "$BENCH_VIDEO_SHA256" ]
}

# The video, checked against BENCH_VIDEO_SHA256 also when it is already there:
# a copy that does not match is fetched again, and one that still does not
# match after that is not used.
ensure_bench_file() {
    local bench_file="$1"
    bench_file_ok "$bench_file" && return 0
    rm -f "$bench_file" "${bench_file}.part" 2>/dev/null

    printf "Downloading bench.mp4...\n"
    if ! curl -fsL --proto '=https' --proto-redir '=https' "$BENCH_VIDEO_URL" \
        -o "${bench_file}.part" 2>/dev/null || ! bench_file_ok "${bench_file}.part"; then
        rm -f "${bench_file}.part" 2>/dev/null
        return 1
    fi
    mv -f "${bench_file}.part" "$bench_file"
}

# Run one ffmpeg transcode. Sets FFMPEG_SPEED to the reported speed, or leaves
# it empty and sets FFMPEG_ERR to the reason ffmpeg gave. It runs in the
# caller's shell rather than in $(...), which is what lets it hand back both.
#
# A failed encode is not always a silent one. When an encoder opens and then
# refuses the parameters - h264_qsv on Jasper Lake declining -global_quality's
# ICQ mode with "invalid video parameters (-15)" - ffmpeg has already printed
# progress lines and its last one reads "speed=N/A". Taking that token at face
# value made the caller believe the encoder had worked, so the VAAPI fallback
# below was never tried and the card was reported as "N/A (h264_qsv)".
#
# Only a token that starts with a digit is a speed, which rejects "N/A" and
# any other placeholder ffmpeg may print, and the exit status has to be 0 as
# well: an encoder that dies mid-run leaves a real-looking speed from the last
# progress line before the error. The output is captured before it is parsed
# rather than piped straight into awk, because in a pipeline $? belongs to awk
# and ffmpeg's own status is lost.
#
# ffmpeg ends every progress update with "\r" so a terminal redraws it in
# place, and only the final report with "\n" - also when stderr is a pipe.
# The whole run is therefore a single line to grep, and "speed=" split on
# that line yields the first update's speed, taken about half a second in
# while hardware init still dominates the elapsed time. The carriage returns
# are turned into newlines first so the last update is the one read.
#
# The reason is kept because a bare "benchmark failed" says nothing: it cannot
# tell a VCRT that ships a broken iHD driver from a kernel whose GPU is wedged,
# and a public report is all there usually is to go on.
ffmpeg_run() {
    local bin="$1" output status speed
    shift
    FFMPEG_SPEED=""
    FFMPEG_ERR=""
    output=$("$bin" -hide_banner "$@" 2>&1)
    status=$?
    if [ "$status" -eq 0 ]; then
        speed=$(printf '%s' "$output" | tr '\r' '\n' | grep "speed=" | tail -n 1 |
            awk -F 'speed=' '{print $2}' | awk '{print $1}')
        case "$speed" in
            [0-9]*) FFMPEG_SPEED="$speed"; return 0 ;;
        esac
    fi
    FFMPEG_ERR=$(ffmpeg_error_line "$output" "$status")
    return 1
}

# Pick the one line of ffmpeg output that explains a failure.
#
# ffmpeg prints the cause first and then wraps it: a VAAPI device that will
# not open reads "libva: .../iHD_drv_video.so init failed", then "Failed to
# initialise VAAPI connection", "Device creation failed", "Failed to set
# value ... for option 'init_hw_device'" and "Error parsing global options".
# The first error-looking line is the cause, so that is the one taken. The
# generic trailers and progress lines are dropped first, as are decoder
# warnings that do not stop a run on their own.
#
# The result ends up in a tab-separated row and in a Discord message, so tabs
# and control characters are stripped and the length is capped.
ffmpeg_error_line() {
    local output="$1" status="$2" lines line
    lines=$(printf '%s\n' "$output" | tr '\r\t' '\n ' |
        grep -v -E '^[[:space:]]*$|^(frame|size)=|speed=|^Conversion failed|^Exiting normally|^Press \[q\]|error while decoding|concealing')
    line=$(printf '%s\n' "$lines" |
        grep -i -m1 -E 'error|fail|invalid|unsupported|not supported|not found|cannot|can.t|could not|unable|denied|no such|not permitted|minimum required')
    [ -z "$line" ] && line=$(printf '%s\n' "$lines" | tail -n 1)
    # "[h264_qsv @ 0x55d0c0a1b2c0] Error ..." -> "h264_qsv: Error ..."
    line=$(printf '%s' "$line" | sed -e 's/^\[\([^]]*\) @ 0x[0-9a-fA-F]*\] */\1: /' |
        tr -cd '[:print:]' | sed -e 's/^ *//' -e 's/ *$//')
    if [ -z "$line" ]; then
        if [ "$status" -gt 128 ]; then
            line="ffmpeg killed by signal $((status - 128))"
        elif [ "$status" -ne 0 ]; then
            line="ffmpeg exited with status $status"
        else
            line="ffmpeg reported no speed"
        fi
    fi
    [ ${#line} -gt 120 ] && line="${line:0:117}..."
    printf '%s' "$line"
}

# A selected GPU test that produced no result still gets a row saying why.
#
# 1.9.11 printed these reasons to the console only, so a run started from Arc
# Control, whose report and Discord post are built from the rows, showed no GPU
# section at all: a GPU that failed looked like a GPU test nobody asked for.
# The value never looks like "<n>x (<encoder>)", the form the score database
# reads as a GPU result.
gpu_no_result() {
    printf "GPU %s: %s\n" "$1" "$2"
    add_row "GPU Benchmark Results" "$1" "$2"
}

# ------------------------------------------------------- GPU clock and GuC/HuC
#
# A GPU with a result gets one short "GPU state" row under it:
#
#   GPU state:           1.20 GHz ✓ ✓
#
# The clock is the highest actual GPU clock sampled while the transcode ran,
# so a GPU held down by a power or clock limit shows it: a slow result with a
# low clock is a limit, a slow result at full clock is something else. The
# two marks are Intel only and always in this order: GuC, then HuC - ✓ when
# the firmware is running (HuC: authenticated), ✗ when the driver should load
# it and it is not running. A firmware the driver does not load by design
# (i915 on Gen9 by default, a GPU without HuC) gets no mark at all. Either
# part is left out when it can not be read: no clock reading means no clock,
# and the marks need debugfs (Intel media does not run well without GuC, and
# without HuC some encoder rate control is missing). It is a row of its own
# because the score database reads "<label>: <n>x (<encoder>)" as a GPU
# result, and anything after the encoder would break that line.
# On Intel it also says how busy the busiest engine was, and a throttle
# reason when the hardware named one (see "Intel load in GPU state" below).

# Where the GPU's actual clock is read, as "<kind> <source>" or nothing.
#
# Intel xe: the GT that carries the video engines. From Meteor Lake on that is
# the separate media GT (gt1), which runs the whole transcode while the render
# GT (gt0) sits idle at 0 MHz; on older chips it is the only GT. i915: the
# media GT (gt/gt1) when there is one, else the GPU's own gt_act_freq_mhz.
# AMD: the current graphics clock level of pp_dpm_sclk (the line marked *).
# NVIDIA: nvidia-smi's clocks.gr for this card.
gpu_clock_source() {
    local slot="$1" vendor="$2" dev gt card src=""
    case "$slot" in
        *:*:*) ;;
        *) slot="0000:${slot}" ;;
    esac
    dev="/sys/bus/pci/devices/$slot"
    case "$vendor" in
        Intel)
            for gt in "$dev"/tile0/gt*; do
                [ -r "$gt/freq0/act_freq" ] || continue
                [ -z "$src" ] && src="$gt/freq0/act_freq"
                if ls "$gt/engines" 2>/dev/null | grep -q '^vcs'; then
                    src="$gt/freq0/act_freq"
                    break
                fi
            done
            if [ -z "$src" ]; then
                for card in "$dev"/drm/card*; do
                    if [ -r "$card/gt/gt1/rps_act_freq_mhz" ]; then
                        src="$card/gt/gt1/rps_act_freq_mhz"
                    elif [ -r "$card/gt_act_freq_mhz" ]; then
                        src="$card/gt_act_freq_mhz"
                    fi
                    [ -n "$src" ] && break
                done
            fi
            [ -n "$src" ] && printf 'file %s' "$src"
            ;;
        AMD)
            [ -r "$dev/pp_dpm_sclk" ] && printf 'sclk %s' "$dev/pp_dpm_sclk"
            ;;
        NVIDIA)
            command -v nvidia-smi >/dev/null 2>&1 && printf 'nvsmi %s' "$slot"
            ;;
    esac
}

# One reading in MHz, or nothing.
gpu_clock_read() {
    case "$1" in
        file) cat "$2" 2>/dev/null ;;
        sclk) awk '/\*/ { gsub(/[^0-9]/, "", $2); print $2; exit }' "$2" 2>/dev/null ;;
        # nvidia-smi writes the bus id with an 8-digit domain (00000000:01:00.0).
        nvsmi) nvidia-smi --query-gpu=pci.bus_id,clocks.gr --format=csv,noheader,nounits 2>/dev/null |
                   awk -F', *' -v s="$2" 'function n(x) { x = tolower(x); sub(/^0+/, "", x); return x }
                                         n($1) == n(s) { print $2; exit }' ;;
    esac
}

# Start sampling the GPU's clock in the background; gpu_clock_stop ends it.
# The sampler also ends on its own when the bench does, so a cancelled run
# leaves nothing behind.
GPU_CLOCK_PID=""
GPU_CLOCK_FILE=""
gpu_clock_start() {
    local src kind pause=0.2 parent=$$
    GPU_CLOCK_PID=""; GPU_CLOCK_FILE=""
    src=$(gpu_clock_source "$1" "$2")
    [ -n "$src" ] || return 0
    kind="${src%% *}"; src="${src#* }"
    [ "$kind" = "nvsmi" ] && pause=0.5
    GPU_CLOCK_FILE=$(mktemp 2>/dev/null) || { GPU_CLOCK_FILE=""; return 0; }
    (
        peak=0
        while kill -0 "$parent" 2>/dev/null; do
            v=$(gpu_clock_read "$kind" "$src")
            case "$v" in
                ''|*[!0-9]*) ;;
                *) [ "$v" -gt "$peak" ] && peak=$v && printf '%s\n' "$peak" > "$GPU_CLOCK_FILE" ;;
            esac
            sleep "$pause" 2>/dev/null || sleep 1
        done
    ) &
    GPU_CLOCK_PID=$!
}

# Stop the sampler and set GPU_CLOCK to the peak as "1.20 GHz", or to nothing
# when there was no plausible reading (none, 0, or above 10 GHz). Called in
# the main shell, not in $(...): only the shell that started the sampler can
# wait for it, and bash reports a job it did not wait for as "Terminated",
# with the sampler's code, in the output.
GPU_CLOCK=""
gpu_clock_stop() {
    local peak=""
    GPU_CLOCK=""
    if [ -n "$GPU_CLOCK_PID" ]; then
        { kill "$GPU_CLOCK_PID"; wait "$GPU_CLOCK_PID"; } 2>/dev/null
    fi
    [ -n "$GPU_CLOCK_FILE" ] && read -r peak < "$GPU_CLOCK_FILE" 2>/dev/null
    [ -n "$GPU_CLOCK_FILE" ] && rm -f "$GPU_CLOCK_FILE"
    GPU_CLOCK_PID=""; GPU_CLOCK_FILE=""
    case "$peak" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$peak" -ge 1 ] && [ "$peak" -le 10000 ] || return 0
    GPU_CLOCK=$(awk -v m="$peak" 'BEGIN { printf "%.2f GHz", m / 1000 }')
}

# ------------------------------------------------- Intel load in GPU state
#
# On an Intel GPU the "GPU state" row also carries, read while the transcode
# ran:
#
#   GPU state:           1.30 GHz ✓ ✓ · load 60%
#
# - "load <n>%": the busy share of the busiest engine class over the ffmpeg
#   process, from its DRM fdinfo (xe drm-cycles against drm-total-cycles,
#   i915 drm-engine in ns against wall time), 100% being one engine busy the
#   whole time. That is the video engines (vcs) on chips that encode H.264
#   there, the render engine (rcs) on older ones; the class is not named. A
#   slow result with a load near 100% is the engine's limit; a low load is
#   time lost outside the GPU (CPU, waits).
# A throttle reason is not shown (owner, 2026-12-15): PL4 and similar are
# named on healthy systems all the time and read like a fault.
#
# Each part is left out when it can not be read. The row still starts with
# the clock as "<n> GHz", the form the score database stores.

# GD_TST (throttle status file) and GD_TPRE (prefix of the throttle reason
# files) for the GT whose clock file is $1.
GD_TST=""; GD_TPRE=""
gpu_detail_gt() {
    local act="$1" dir
    GD_TST=""; GD_TPRE=""
    dir=${act%/*}
    case "$act" in
        */freq0/act_freq)
            GD_TST="$dir/throttle/status"; GD_TPRE="$dir/throttle/reason_" ;;
        */rps_act_freq_mhz)
            GD_TST="$dir/throttle_reason_status"; GD_TPRE="$dir/throttle_reason_" ;;
        */gt_act_freq_mhz)
            if [ -r "$dir/gt/gt0/throttle_reason_status" ]; then
                GD_TST="$dir/gt/gt0/throttle_reason_status"; GD_TPRE="$dir/gt/gt0/throttle_reason_"
            fi ;;
    esac
    return 0
}

# GD_FOUND: the pid of an ffmpeg below process $1 (the bench), or nothing.
# VCRT's bin/ffmpeg is a script that execs ffmpeg.bin, so the script and the
# binary are one process ("ffmpeg", then "ffmpeg.bin"). Builtins only: it
# runs in the sampler, next to the transcode it measures.
gpu_detail_find() {
    local p c q n line
    local -a st
    GD_FOUND=""
    for p in /proc/[0-9]*; do
        c=""
        read -r c 2>/dev/null < "$p/comm" || continue
        case "$c" in
            ffmpeg*) ;;
            *) continue ;;
        esac
        q=${p#/proc/}; n=0
        while [ "$n" -lt 8 ] && [ -n "$q" ] && [ "$q" != 0 ] && [ "$q" != 1 ]; do
            # The parent is the second field after the comm in stat.
            line=""
            read -r line 2>/dev/null < "/proc/$q/stat"
            q=""
            case "$line" in
                *") "*) set -f; st=(${line##*) }); set +f; q=${st[1]} ;;
            esac
            [ "$q" = "$1" ] && { GD_FOUND=${p#/proc/}; return 0; }
            n=$((n + 1))
        done
    done
    return 0
}

# GD_SNAP for process $1 and PCI device $2: "<uptime cs>" and one
# "<class>:<busy>:<total>:<capacity>" per engine class (xe: busy and total in
# GPU cycles; i915: busy in ns, total "-"). DRM clients are counted once even
# when several fds share one. Builtins only, like gpu_detail_find.
gpu_detail_snap() {
    local pid="$1" pdev="$2" up rest line f k v drv cid dev ids=" " tmp kv cls all
    local -A busy=() tot=() cap=()
    GD_SNAP=""
    read -r up rest < /proc/uptime || return 1
    up=${up/./}
    [ -d "/proc/$pid" ] || return 1
    GD_SNAP="$((10#$up))"
    for f in /proc/"$pid"/fdinfo/*; do
        # DRM nodes are character devices; pipes, sockets and files are not.
        [ -c "/proc/$pid/fd/${f##*/}" ] || continue
        drv=""; cid=""; dev=""; tmp=""; all=""
        # In one read: a line-wise read seeks back after each line, and procfs
        # then writes the file anew, with counters of other lengths, so lines
        # go missing. With no delimiter to find, read takes it byte by byte.
        IFS= read -r -d '' all 2>/dev/null < "$f"
        while [ -n "$all" ]; do
            line=${all%%$'\n'*}
            [ "$line" = "$all" ] && all="" || all=${all#*$'\n'}
            k=${line%%:*}; v=${line#*:}
            v=${v#"${v%%[![:space:]]*}"}; v=${v%% *}
            case "$k" in
                drm-driver) drv=$v ;;
                drm-client-id) cid=$v ;;
                drm-pdev) dev=$v ;;
                drm-engine-capacity-*|drm-cycles-*|drm-total-cycles-*|drm-engine-*) tmp="$tmp ${k#drm-}=$v" ;;
            esac
        done
        case "$drv" in
            i915|xe) ;;
            *) continue ;;
        esac
        [ -n "$dev" ] && [ "$dev" != "$pdev" ] && continue
        case "$ids" in
            *" $cid "*) continue ;;
        esac
        ids="$ids$cid "
        for kv in $tmp; do
            k=${kv%%=*}; v=${kv#*=}
            case "$v" in
                ''|*[!0-9]*) continue ;;
            esac
            case "$k" in
                engine-capacity-*) cls=${k#engine-capacity-}; cap[$cls]=$v ;;
                total-cycles-*) cls=${k#total-cycles-}; [ "$v" -gt "${tot[$cls]:-0}" ] && tot[$cls]=$v ;;
                cycles-*) cls=${k#cycles-}; busy[$cls]=$(( ${busy[$cls]:-0} + v )) ;;
                engine-*) cls=${k#engine-}; busy[$cls]=$(( ${busy[$cls]:-0} + v )); tot[$cls]=- ;;
            esac
        done
    done
    for cls in "${!busy[@]}"; do
        GD_SNAP="$GD_SNAP $cls:${busy[$cls]}:${tot[$cls]:--}:${cap[$cls]:-1}"
    done
    return 0
}

# Start the sampler for GPU $1 (PCI slot) of vendor $2; gpu_detail_stop ends
# it. Intel only. Like the clock sampler, it ends on its own with the bench.
GPU_DETAIL_PID=""
GPU_DETAIL_FILE=""
gpu_detail_start() {
    local slot="$1" parent=$$ src act=""
    GPU_DETAIL_PID=""; GPU_DETAIL_FILE=""; GD_TST=""; GD_TPRE=""
    [ "$2" = "Intel" ] || return 0
    case "$slot" in
        *:*:*) ;;
        *) slot="0000:${slot}" ;;
    esac
    src=$(gpu_clock_source "$slot" "$2")
    [ "${src%% *}" = "file" ] && act="${src#* }"
    [ -n "$act" ] && gpu_detail_gt "$act"
    GPU_DETAIL_FILE=$(mktemp 2>/dev/null) || { GPU_DETAIL_FILE=""; return 0; }
    (
        local v s r lim="" pid="" efirst="" last=""
        while kill -0 "$parent" 2>/dev/null; do
            # Throttle reasons only count while the GT runs: an idle GT's
            # limits say nothing about the transcode.
            v=""
            [ -n "$act" ] && [ -n "$GD_TST" ] && read -r v 2>/dev/null < "$act"
            case "$v" in
                ''|*[!0-9]*|0) ;;
                *)
                    s=""
                    read -r s 2>/dev/null < "$GD_TST"
                    if [ "$s" = 1 ]; then
                        for r in pl1 pl2 pl4 thermal prochot ratl vr_thermalert vr_tdc; do
                            s=""
                            read -r s 2>/dev/null < "$GD_TPRE$r"
                            [ "$s" = 1 ] || continue
                            case "+$lim+" in
                                *"+$r+"*) ;;
                                *) lim="${lim:+$lim+}$r" ;;
                            esac
                        done
                    fi ;;
            esac
            # The ffmpeg that runs now; a new one (a VAAPI run after a failed
            # QSV run) starts the measurement over, so it covers the run that
            # gave the result.
            [ -n "$pid" ] && [ ! -d "/proc/$pid" ] && pid=""
            if [ -z "$pid" ]; then
                gpu_detail_find "$parent"
                if [ -n "$GD_FOUND" ]; then
                    pid=$GD_FOUND; efirst=""; last=""
                fi
            fi
            if [ -n "$pid" ] && gpu_detail_snap "$pid" "$slot"; then
                # Engine figures start with the first reading that has them.
                if [ "${GD_SNAP#* }" != "$GD_SNAP" ]; then
                    [ -z "$efirst" ] && efirst=$GD_SNAP
                    last=$GD_SNAP
                fi
            fi
            printf 'lim %s\nefirst %s\nlast %s\n' "${lim:--}" "$efirst" "$last" > "$GPU_DETAIL_FILE"
            sleep 0.2 2>/dev/null || sleep 1
        done
    ) &
    GPU_DETAIL_PID=$!
}

# Stop the sampler and set GPU_LOAD to the " · load ..%" part when read,
# or to nothing. Called in the main shell, for the same
# reason as gpu_clock_stop.
GPU_LOAD=""
gpu_detail_stop() {
    local key rest lim="" efirst="" last="" load
    GPU_LOAD=""
    if [ -n "$GPU_DETAIL_PID" ]; then
        { kill "$GPU_DETAIL_PID"; wait "$GPU_DETAIL_PID"; } 2>/dev/null
    fi
    if [ -n "$GPU_DETAIL_FILE" ]; then
        while read -r key rest; do
            case "$key" in
                lim) lim=$rest ;;
                efirst) efirst=$rest ;;
                last) last=$rest ;;
            esac
        done 2>/dev/null < "$GPU_DETAIL_FILE"
        rm -f "$GPU_DETAIL_FILE"
    fi
    GPU_DETAIL_PID=""; GPU_DETAIL_FILE=""

    # The busiest engine class from efirst to last. xe: cycles against the
    # GPU's total cycles; i915 (total "-"): ns against uptime in 1/100 s.
    load=$(awk -v a="$efirst" -v b="$last" 'BEGIN {
        na = split(a, x, " "); nb = split(b, y, " ")
        if (na < 2 || nb < 2) exit
        dt = y[1] - x[1]
        for (i = 2; i <= na; i++) { split(x[i], f, ":"); b0[f[1]] = f[2]; t0[f[1]] = f[3] }
        best = -1
        for (i = 2; i <= nb; i++) {
            split(y[i], f, ":"); c = f[1]
            if (!(c in b0)) continue
            if (f[3] == "-") {
                if (dt <= 0) continue
                p = (f[2] - b0[c]) / (dt * 1e7) * 100
            } else {
                if (f[3] - t0[c] <= 0) continue
                p = (f[2] - b0[c]) / (f[3] - t0[c]) * 100
            }
            if (p > best) best = p
        }
        if (best >= 0) printf "load %d%%", best + 0.5
    }')

    [ -n "$load" ] && GPU_LOAD="$GPU_LOAD · $load"
    return 0
}

# ok, bad or nothing for one GuC/HuC debugfs file. ok: "status: RUNNING"
# (i915 5.x+, xe; HuC: authenticated), "PRELOADED" (xe on a VF, loaded by the
# host) or "load: SUCCESS" (older i915). Nothing when the driver does not load
# that firmware by design: "GuC/HuC disabled" or "status: DISABLED" (i915's
# enable_guc default or parameter, a *_firmware_path=""), "N/A" or "not
# supported" (the hardware has none, e.g. HuC on xe's render GT), "load: NONE"
# (older i915, not attempted), and an unreadable file. Any other status
# (MISSING, ERROR, INIT FAIL, LOAD FAIL, TRANSFERRED, ...) is a firmware the
# driver wanted that is not running: bad.
uc_state() {
    local info st
    info=$(cat "$1" 2>/dev/null)
    [ -n "$info" ] || return 0
    st=$(printf '%s\n' "$info" | sed -n -E 's/^[[:space:]]*(status|load):[[:space:]]*//p' | head -n 1)
    case "$st" in
        '') ;;
        RUNNING*|SUCCESS*|PRELOADED*|running*|success*|preloaded*) printf 'ok' ;;
        N/A*|n/a*|DISABLED*|disabled*|NONE*|none*) ;;
        *) printf 'bad' ;;
    esac
}

# Which firmware i915 is set to load on this GPU, from enable_guc (bit 0 GuC
# submission, bit 1 HuC; GuC is loaded for either): "guc huc", "guc", "none",
# or nothing when unknown. The per-device value in debugfs is the one in
# effect: the module parameter stays -1 ("auto") while i915 itself picks the
# platform default (none before Gen12 and on Tiger/Rocket Lake, HuC only on
# Alder Lake-S, both from Alder Lake-P/Raptor Lake-S on). The module parameter
# is only used when it was set explicitly.
i915_uc_wanted() {
    local dbg="$1" v=""
    [ -r "$dbg/i915_params/enable_guc" ] && v=$(cat "$dbg/i915_params/enable_guc" 2>/dev/null)
    case "$v" in
        ''|*[!0-9]*) v=$(cat /sys/module/i915/parameters/enable_guc 2>/dev/null) ;;
    esac
    case "$v" in
        ''|*[!0-9]*) return 0 ;;
    esac
    if [ $((v & 2)) -ne 0 ]; then
        printf 'guc huc'
    elif [ $((v & 1)) -ne 0 ]; then
        printf 'guc'
    else
        printf 'none'
    fi
}

# The Intel marks, "<GuC> <HuC>" (see above). A mark is shown only where the
# driver is supposed to load that firmware: xe always loads GuC, and HuC where
# the GPU has one; i915 as enable_guc says. Where it does not (Gen9 on i915's
# default, a GPU without HuC), there is no mark at all, and also when debugfs
# can not be read. ✗ is a firmware the driver wanted that is not running. GuC
# runs on every GT and must run on all of them; HuC sits on one GT only (the
# media GT from Meteor Lake on, the others say N/A), so one that runs is
# enough. HuC is never loaded without GuC, so a single mark is always GuC.
gpu_uc_marks() {
    local slot="$1" dbg f st guc="" huc="" mounted="" drv="" wanted=""
    case "$slot" in
        *:*:*) ;;
        *) slot="0000:${slot}" ;;
    esac
    [ -e "/sys/bus/pci/devices/$slot/driver" ] &&
        drv=$(basename "$(readlink -f "/sys/bus/pci/devices/$slot/driver")" 2>/dev/null)
    if ! grep -q ' /sys/kernel/debug debugfs ' /proc/mounts 2>/dev/null; then
        mount -t debugfs -o ro debugfs /sys/kernel/debug 2>/dev/null && mounted=yes
    fi
    for dbg in /sys/kernel/debug/dri/*; do
        [ -r "$dbg/name" ] || continue
        case "$(cat "$dbg/name" 2>/dev/null)" in
            *"$slot"*) ;;
            *) continue ;;
        esac
        [ "$drv" = "i915" ] && wanted=$(i915_uc_wanted "$dbg")
        for f in "$dbg"/gt*/uc/guc_info "$dbg"/i915_guc_load_status; do
            st=$(uc_state "$f")
            case "$st" in
                ok) [ -z "$guc" ] && guc=ok ;;
                bad) guc=bad ;;
            esac
        done
        for f in "$dbg"/gt*/uc/huc_info "$dbg"/i915_huc_load_status; do
            st=$(uc_state "$f")
            case "$st" in
                ok) huc=ok ;;
                bad) [ "$huc" = ok ] || huc=bad ;;
            esac
        done
        break
    done
    [ -n "$mounted" ] && umount /sys/kernel/debug 2>/dev/null
    # What i915 is not set to load is never a failure, whatever debugfs says.
    case "$wanted" in
        none) guc=""; huc="" ;;
        guc) huc="" ;;
    esac
    [ -n "$guc" ] && guc=$([ "$guc" = ok ] && printf '✓' || printf '✗')
    [ -n "$huc" ] && huc=$([ "$huc" = ok ] && printf '✓' || printf '✗')
    printf '%s' "${guc}${guc:+${huc:+ }}${huc}"
}

# Why an Intel or AMD GPU gave no result, as a short phrase for its row:
# "not possible (<phrase>)". Taken from what is known about the card, in the
# order the stack is built (driver, render node, access, firmware, VA-API),
# and only then from ffmpeg's own error, mapped to a phrase. Only fixed words
# come out: never a path, a serial or ffmpeg's text, and never "<n>x (...)".
gpu_fail_reason() {
    local slot="$1" vendor="$2" node="$3" err="$4"
    case "$slot" in
        *:*:*) ;;
        *) slot="0000:${slot}" ;;
    esac
    if [ ! -e "/sys/bus/pci/devices/$slot/driver" ]; then
        printf 'no GPU device: driver not loaded'; return
    fi
    if [ -z "$node" ] || [ ! -e "$node" ]; then
        printf 'no render device'; return
    fi
    if [ ! -r "$node" ] || [ ! -w "$node" ]; then
        printf 'no permission on the render device'; return
    fi
    case "$err" in
        *[Pp]ermission\ denied*|*[Oo]peration\ not\ permitted*)
            printf 'no permission on the render device'; return ;;
    esac
    if [ "$vendor" = "Intel" ]; then
        case "$(gpu_uc_marks "$slot")" in
            *✗*) printf 'GPU firmware not loaded'; return ;;
        esac
    fi
    if [ "$has_vaapi" != "yes" ] && [ "$has_qsv" != "yes" ]; then
        printf 'VA-API not available'; return
    fi
    case "$(printf '%s' "$err" | tr '[:upper:]' '[:lower:]')" in
        *libva*|*vainitialize*|*"va display"*|*"vaapi connection"*|*"device creation failed"*|*_drv_video*|*"init failed"*)
            printf 'VA-API not available' ;;
        *)
            printf 'encoder failed' ;;
    esac
}

run_gpu_benchmark() {
    local bench_file

    local gpus=() gpu
    while IFS= read -r gpu; do
        [ -n "$gpu" ] && gpus+=("$gpu")
    done < <(list_gpus)

    if [ ${#gpus[@]} -eq 0 ]; then
        gpu_no_result "Status" "No compatible GPU detected"
        return
    fi

    if ! command -v "$FFMPEG_BIN" >/dev/null 2>&1; then
        gpu_no_result "Status" "VCRT not found, skipped"
        return
    fi

    local encoders has_nvenc has_qsv has_vaapi
    encoders=$("$FFMPEG_BIN" -hide_banner -encoders 2>/dev/null)
    has_nvenc=$(printf "%s" "$encoders" | grep -q "h264_nvenc" && echo yes || echo no)
    has_qsv=$(printf "%s" "$encoders" | grep -q "h264_qsv" && echo yes || echo no)
    has_vaapi=$(printf "%s" "$encoders" | grep -q "h264_vaapi" && echo yes || echo no)

    if ! bench_file=$(bench_file_path) || ! ensure_bench_file "$bench_file"; then
        gpu_no_result "Status" "Could not download the benchmark video, or it did not match its checksum"
        return
    fi

    # Number identically named cards (#1, #2, ...) so their rows stay distinct
    # without exposing PCI slots.
    local -A name_count=() name_seen=()
    local entry slot vendor model label node speed used_encoder note missing_pkg gpu_err index=0
    local clock marks state state_key
    for entry in "${gpus[@]}"; do
        IFS='|' read -r slot vendor model <<< "$entry"
        label="$vendor ${model:-GPU}"
        name_count["$label"]=$(( ${name_count["$label"]:-0} + 1 ))
    done

    for entry in "${gpus[@]}"; do
        index=$((index + 1))
        IFS='|' read -r slot vendor model <<< "$entry"
        label="$vendor ${model:-GPU}"
        if [ "${name_count["$label"]}" -gt 1 ]; then
            name_seen["$label"]=$(( ${name_seen["$label"]:-0} + 1 ))
            label="$label #${name_seen["$label"]}"
        fi

        printf "Testing GPU %d/%d: %s\n" "$index" "${#gpus[@]}" "$label"

        speed=""; used_encoder=""; note=""; missing_pkg=""; gpu_err=""
        node=$(render_node_for_slot "$slot")
        gpu_clock_start "$slot" "$vendor"
        gpu_detail_start "$slot" "$vendor"

        if [ "$vendor" = "NVIDIA" ]; then
            if ! command -v nvidia-smi >/dev/null 2>&1; then
                note="no driver"
            else
                if [ "$has_nvenc" = "yes" ]; then
                    printf "Running GPU Benchmark...\n"
                    if ffmpeg_run "$FFMPEG_BIN" -hwaccel cuda -hwaccel_output_format cuda \
                        -c:v h264_cuvid -i "$bench_file" -c:v h264_nvenc -preset p4 -an -sn -dn -f null -; then
                        speed="$FFMPEG_SPEED"; used_encoder="h264_nvenc"
                    fi
                fi

                # NVDEC + CPU encode, when the card can decode but not encode.
                #
                # This is the 470 branch's situation and it is a version floor
                # rather than a missing capability: ffmpeg requires NVENC API
                # 12.2 and 470 provides 11.1, so h264_nvenc refuses to open
                # ("The minimum required Nvidia driver for nvenc is 550.54.14
                # or newer") while NVDEC works perfectly. Kepler cards have no
                # newer driver available, so reporting N/A hid a GPU that was
                # in fact doing the heavier half of the work.
                #
                # Decode on the GPU, encode with libx264.
                if [ -z "$speed" ]; then
                    printf "Running GPU Benchmark...\n"
                    if ffmpeg_run "$FFMPEG_BIN" -hwaccel cuda \
                        -c:v h264_cuvid -i "$bench_file" \
                        -c:v libx264 -preset veryfast -an -sn -dn -f null -; then
                        speed="$FFMPEG_SPEED"; used_encoder="nvdec decode + libx264"
                    fi
                fi
            fi
        else
            # Intel and AMD: VAAPI first, on the render node belonging to this
            # specific card; QSV (Intel only) when VAAPI gave no result. QSV
            # runs on top of VAAPI and was slower on the same card (HD 630:
            # 79x QSV, 94x VAAPI), and VAAPI is the one path both vendors share.
            # Audio, subtitles and data stay out (-an -sn -dn), as with NVENC.
            [ -z "$node" ] && [ ${#gpus[@]} -eq 1 ] && node=$(any_render_node)

            if [ "$has_vaapi" = "yes" ] && [ -n "$node" ]; then
                printf "Running GPU Benchmark...\n"
                if ffmpeg_run "$FFMPEG_BIN" -init_hw_device "vaapi=va:$node" \
                    -hwaccel vaapi -hwaccel_output_format vaapi -hwaccel_device va \
                    -i "$bench_file" -c:v h264_vaapi -global_quality 25 -an -sn -dn -f null -; then
                    speed="$FFMPEG_SPEED"; used_encoder="h264_vaapi"
                else
                    gpu_err="$FFMPEG_ERR"
                fi
            fi

            if [ -z "$speed" ] && [ "$vendor" = "Intel" ] && [ "$has_qsv" = "yes" ]; then
                printf "Running GPU Benchmark...\n"
                if [ -n "$node" ]; then
                    ffmpeg_run "$FFMPEG_BIN" -init_hw_device "qsv=hw,child_device=$node" \
                        -hwaccel qsv -hwaccel_output_format qsv -c:v h264_qsv -i "$bench_file" \
                        -c:v h264_qsv -preset medium -global_quality 25 -an -sn -dn -f null -
                else
                    ffmpeg_run "$FFMPEG_BIN" -init_hw_device qsv=hw \
                        -hwaccel qsv -hwaccel_output_format qsv -c:v h264_qsv -i "$bench_file" \
                        -c:v h264_qsv -preset medium -global_quality 25 -an -sn -dn -f null -
                fi
                if [ -n "$FFMPEG_SPEED" ]; then
                    speed="$FFMPEG_SPEED"; used_encoder="h264_qsv"
                elif [ -z "$gpu_err" ]; then
                    gpu_err="$FFMPEG_ERR"
                fi
            fi

            # The vendor drivers are separate packages: since vcrt 1.1.7 the
            # base package carries no Intel driver, and never an AMD one. A
            # failure without the vendor package is that, before anything
            # ffmpeg says about it, and the row says only that and what to
            # do.
            if [ -z "$speed" ] && [ -z "$note" ]; then
                if [ "$vendor" = "Intel" ] && [ ! -d /var/packages/vcrt-intel/target ]; then
                    missing_pkg="Video Compute Runtime - Intel"
                elif [ "$vendor" = "AMD" ] && [ ! -d /var/packages/vcrt-amd/target ]; then
                    missing_pkg="Video Compute Runtime - AMD"
                fi
            fi

        fi

        gpu_clock_stop
        clock="$GPU_CLOCK"
        gpu_detail_stop

        if [ -n "$speed" ]; then
            add_row "GPU Benchmark Results" "$label" "${speed} (${used_encoder})"
            # The clock and the Intel GuC/HuC marks, each only when read;
            # numbered like the diagnostics row when there are several GPUs.
            marks=""
            [ "$vendor" = "Intel" ] && marks=$(gpu_uc_marks "$slot")
            # Intel: load (see gpu_detail_stop).
            state="${clock}${clock:+${marks:+ }}${marks}${GPU_LOAD}"
            state="${state# · }"
            if [ -n "$state" ]; then
                state_key="GPU state"
                [ ${#gpus[@]} -gt 1 ] && state_key="GPU state ${index}"
                printf "%s: %s\n" "$state_key" "$state"
                add_row "GPU Benchmark Results" "$state_key" "$state"
            fi
        elif [ -n "$missing_pkg" ]; then
            gpu_no_result "$label" "not possible (install ${missing_pkg} from Package Center)"
        elif [ "$note" = "no driver" ]; then
            gpu_no_result "$label" "not possible (no driver)"
        else
            gpu_no_result "$label" "not possible ($(gpu_fail_reason "$slot" "$vendor" "$node" "$gpu_err"))"
        fi
    done
}

# ----------------------------------------------------------------------- CPU

# Run "openssl speed" for one hash algorithm and return the throughput of the
# largest block size in kB/s. Only algorithms without a hardware path are used,
# otherwise results are not comparable across CPUs.
#
# $3, a block size, runs that size only (-bytes, OpenSSL 1.1.1 and later):
# the per-core-type runs take the largest size, the one scored, in a sixth of
# the time.
hash_throughput() {
    local algo=$1 seconds=${2:-1} bytes=$3 line
    line=$(openssl speed $HASH_ELAPSED -seconds "$seconds" ${bytes:+-bytes "$bytes"} "$algo" 2>/dev/null | grep -E "^(${algo}|[[:alnum:]_-]+)[[:space:]]+[0-9.]+k" | tail -1)
    [ -z "$line" ] && return 1
    # Last column is the throughput for the biggest block size (in kB/s).
    printf "%s" "$line" | awk '{ v=$NF; sub(/k$/, "", v); if (v+0 > 0) printf "%d", v+0 }'
}

# Score raw throughput (kB/s). $2 is the thread count it was gathered over,
# 1 meaning no damping. awk does the maths because bash has no float or pow.
cpu_score_from_raw() {
    local raw=$1 threads=${2:-1}
    { [ -z "$raw" ] || [ "$raw" -le 0 ]; } && return 1

    awk -v raw="$raw" -v t="$threads" \
        -v cal="$CPU_CAL" -v g="$CPU_EXP" -v ref="$CPU_REF" \
        -v d="$MT_DIV" -v e="$MT_EXP" '
        BEGIN {
            if (t > 1) {
                # Normalised so a single thread is undamped.
                norm = 1 / (1 + (1 / d) ^ e)
                raw = raw * ((1 / (1 + (t / d) ^ e)) / norm)
            }
            s = exp(g * log(raw / cal)) * exp((1 - g) * log(ref))
            if (s < 1) s = 1
            printf "%d", s + 0.5
        }'
}

# Averaged sha512+md5 throughput (kB/s) of a single worker, scored. $1: a
# block size for hash_throughput.
hash_score_single() {
    local sha md5
    sha=$(hash_throughput sha512 "$HASH_SECONDS" "$1") || return 1
    md5=$(hash_throughput md5 "$HASH_SECONDS" "$1") || return 1
    { [ -z "$sha" ] || [ -z "$md5" ]; } && return 1
    cpu_score_from_raw $(( (sha + md5) / 2 )) 1
}

# Same as above but with one openssl worker per thread, summing the throughput
# so the result scales with core count before damping.
hash_score_multi() {
    local tmpdir core algo sha=0 md5=0 v
    tmpdir=$(mktemp -d 2>/dev/null) || return 1

    for algo in sha512 md5; do
        for core in $(seq 1 "$THREADS"); do
            ( hash_throughput "$algo" "$HASH_SECONDS" > "$tmpdir/$algo.$core" 2>/dev/null ) &
        done
        wait
    done

    for core in $(seq 1 "$THREADS"); do
        v=$(cat "$tmpdir/sha512.$core" 2>/dev/null); [ -n "$v" ] && sha=$(( sha + v ))
        v=$(cat "$tmpdir/md5.$core" 2>/dev/null);    [ -n "$v" ] && md5=$(( md5 + v ))
    done
    rm -rf "$tmpdir" 2>/dev/null

    { [ "$sha" -le 0 ] || [ "$md5" -le 0 ]; } && return 1
    cpu_score_from_raw $(( (sha + md5) / 2 )) "$THREADS"
}

# ------------------------------------------------------- CPU core types (1.9.17)
#
# On a hybrid CPU (Intel P/E/LP E-cores, AMD Zen 5 + Zen 5c) one thread runs
# at very different speeds depending on the core, and an unpinned single-core
# test runs wherever the scheduler puts it; DSM's 5.10 kernel often picks an
# E-core. So "Single Core" runs pinned to the fastest core, on every CPU, and
# keeps meaning what the score database compares. A hybrid CPU adds one row per
# other core type, e.g. "Single Core E-core" and "Single Core LP E-core". The
# database and Arc Control read "Single Core:" exactly, so these never count
# as the main value. Without a way to pin, the test runs unpinned as before;
# on a hybrid CPU a "Note" row says so.
#
# Core types, from the first source that answers:
#   1. /sys/devices/cpu_core/cpus and cpu_atom/cpus (kernel 5.13+);
#   2. CPUID through /dev/cpu/N/cpuid: Intel leaf 0x1A (0x40 Core, 0x20 Atom)
#      when leaf 7 says hybrid, AMD leaf 0x80000026 (EBX 31:28, 0 performance,
#      1 efficiency) when its EAX bit 30 says so. A CPU that says it is not
#      hybrid has one type, whatever its clocks say;
#   3. cpuinfo_max_freq per CPU (else ACPI CPPC highest_perf), a new type
#      where the next value is more than 10% lower: favoured cores (Turbo Boost
#      Max 3.0, AMD preferred cores) are a few percent apart, core types more.
# Intel Atom cores without an L3 while others have one (the SoC tile of Meteor
# and Arrow Lake H, Lunar Lake), or more than 10% slower than the fastest Atom
# core, are LP E-cores. Each type is pinned to its fastest CPU (max clock,
# then CPPC), CPU 0 last among equals.

# A kernel CPU list ("0-3,8") as one number per line.
cpulist_expand() {
    printf '%s\n' "$1" | tr ',' '\n' | awk -F- '
        NF == 1 && $1 ~ /^[0-9]+$/ { print $1 }
        NF == 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { for (i = $1; i <= $2; i++) print i }'
}

# Online CPUs this process may run on, one per line.
cpus_usable() {
    local online allowed
    online=$(tr -d ' \n' < /sys/devices/system/cpu/online 2>/dev/null)
    allowed=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' /proc/self/status 2>/dev/null)
    [ -n "$online" ] || online="$allowed"
    [ -n "$allowed" ] || allowed="$online"
    awk 'NR == FNR { a[$1] = 1; next } ($1 in a)' \
        <(cpulist_expand "$allowed") <(cpulist_expand "$online") 2>/dev/null
}

# One CPUID leaf (subleaf 0) on one CPU as decimal "eax ebx ecx edx". The
# device takes the leaf as file offset; dd seeks only in whole blocks, so a
# first dd moves the shared offset byte-wise and a second one reads 16 bytes.
cpuid_regs() {
    local out
    [ -r "/dev/cpu/$1/cpuid" ] || return 1
    out=$({ dd bs=1 skip=$(($2)) count=0 2>/dev/null; dd bs=16 count=1 2>/dev/null; } \
        < "/dev/cpu/$1/cpuid" | od -An -tu4 2>/dev/null | xargs)
    case "$out" in
        ''|*[!0-9\ ]*) return 1 ;;
    esac
    set -- $out
    [ $# -eq 4 ] || return 1
    printf '%s' "$out"
}

# Fills CT_LABEL, CT_CPUS (as ranges) and CT_PIN (one CPU of that type), fastest
# type first, and CT_FROM with the source. One entry: not a hybrid CPU.
CT_LABEL=(); CT_CPUS=(); CT_PIN=(); CT_FROM=""
cpu_core_types() {
    local cpus c d t r f p l3 vendor first types="" table="" core atom line
    CT_LABEL=(); CT_CPUS=(); CT_PIN=(); CT_FROM=""
    cpus=$(cpus_usable)
    [ -n "$cpus" ] || return 0
    vendor=$(sed -n 's/^vendor_id[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)
    case "$vendor" in
        *Intel*) vendor=Intel ;;
        *AMD*)   vendor=AMD ;;
    esac
    first=$(printf '%s\n' "$cpus" | head -n 1)

    if [ -r /sys/devices/cpu_core/cpus ] && [ -r /sys/devices/cpu_atom/cpus ]; then
        core=" $(cpulist_expand "$(cat /sys/devices/cpu_core/cpus)" | xargs) "
        atom=" $(cpulist_expand "$(cat /sys/devices/cpu_atom/cpus)" | xargs) "
        for c in $cpus; do
            case "$core" in *" $c "*) t=P ;; *) case "$atom" in *" $c "*) t=A ;; *) t="?" ;; esac ;; esac
            types="${types}${c} ${t}
"
        done
        CT_FROM="cpu_core/cpu_atom"
    elif r=$(cpuid_regs "$first" 0); then
        CT_FROM="CPUID"
        set -- $r
        if [ "$vendor" = Intel ] && [ "$1" -ge 26 ] && r=$(cpuid_regs "$first" 7) &&
           set -- $r && [ $(( ($4 >> 15) & 1 )) -eq 1 ]; then
            for c in $cpus; do
                t="?"
                if r=$(cpuid_regs "$c" 0x1a); then
                    set -- $r
                    case $(( ($1 >> 24) & 0xff )) in
                        64) t=P ;;
                        32) t=A ;;
                    esac
                fi
                types="${types}${c} ${t}
"
            done
        elif [ "$vendor" = AMD ] && r=$(cpuid_regs "$first" 0x80000000) && set -- $r &&
             [ "$1" -ge $((0x80000026)) ] && r=$(cpuid_regs "$first" 0x80000026) &&
             set -- $r && [ $(( ($1 >> 30) & 1 )) -eq 1 ]; then
            for c in $cpus; do
                t="?"
                if r=$(cpuid_regs "$c" 0x80000026); then
                    set -- $r
                    case $(( ($2 >> 28) & 0xf )) in
                        0) t=P ;;
                        1) t=C ;;
                    esac
                fi
                types="${types}${c} ${t}
"
            done
        else
            # Not hybrid, by its own word.
            for c in $cpus; do types="${types}${c} P
"; done
        fi
    else
        CT_FROM="max clock"
        for c in $cpus; do types="${types}${c} ?
"; done
    fi

    while read -r c t; do
        [ -n "$c" ] || continue
        d="/sys/devices/system/cpu/cpu$c"
        f=$(cat "$d/cpufreq/cpuinfo_max_freq" 2>/dev/null)
        p=$(cat "$d/acpi_cppc/highest_perf" 2>/dev/null)
        l3=-
        if [ -d "$d/cache" ]; then
            l3=0
            grep -qx 3 "$d"/cache/index*/level 2>/dev/null && l3=1
        fi
        table="${table}${c} ${t} ${f:-0} ${p:-0} ${l3}
"
    done <<< "$types"

    while IFS='|' read -r line c d; do
        [ -n "$line" ] || continue
        CT_LABEL+=("$line"); CT_CPUS+=("$c"); CT_PIN+=("$d")
    done < <(printf '%s' "$table" | awk -v vendor="$vendor" '
        function num(x) { return (x ~ /^[0-9]+$/) ? x + 0 : 0 }
        # Speed clusters of the CPUs whose type is "want": clu[i] = 1 for the
        # fastest, +1 at every step down of more than 10%.
        function cluster(want,    i, j, k, v, nv, vals, tmp, rank) {
            nv = 0
            for (i = 1; i <= n; i++) {
                if (ty[i] != want) continue
                for (j = 1; j <= nv; j++) if (vals[j] == m[i]) break
                if (j > nv) vals[++nv] = m[i]
            }
            for (i = 2; i <= nv; i++) {
                v = vals[i]
                for (j = i - 1; j >= 1 && vals[j] < v; j--) vals[j + 1] = vals[j]
                vals[j + 1] = v
            }
            k = 1
            for (j = 1; j <= nv; j++) {
                if (j > 1 && vals[j] < vals[j - 1] * 0.9) k++
                rank[vals[j]] = k
            }
            for (i = 1; i <= n; i++) if (ty[i] == want) clu[i] = rank[m[i]]
        }
        function ranges(s,    a, k, i, j, v, out, lo, sep, item) {
            k = split(s, a, " ")
            for (i = 2; i <= k; i++) {
                v = a[i] + 0
                for (j = i - 1; j >= 1 && a[j] + 0 > v; j--) a[j + 1] = a[j]
                a[j + 1] = v
            }
            out = ""
            for (i = 1; i <= k; i = j + 1) {
                lo = a[i]; j = i
                while (j < k && a[j + 1] == a[j] + 1) j++
                # No "out (": busybox awk reads a name before "(" as a call.
                sep = (out == "") ? "" : ","
                item = (j > i) ? lo "-" a[j] : lo
                out = out sep item
            }
            return out
        }
        NF >= 5 {
            n++; cpu[n] = $1 + 0; ty[n] = $2; f[n] = num($3); p[n] = num($4); l3[n] = $5
            if ($5 == "1") anyl3 = 1
        }
        END {
            if (n == 0) exit
            allf = allp = 1; fd = pd = 0
            for (i = 1; i <= n; i++) {
                if (f[i] <= 0) allf = 0
                if (p[i] <= 0) allp = 0
                if (f[i] != f[1]) fd = 1
                if (p[i] != p[1]) pd = 1
            }
            for (i = 1; i <= n; i++) {
                if (allf && fd) m[i] = f[i]
                else if (allp && pd) m[i] = p[i]
                else m[i] = 0
                key[i] = f[i] * 1000 + p[i]
            }
            unknown = 0
            for (i = 1; i <= n; i++) if (ty[i] == "?") unknown = 1
            if (unknown) {
                for (i = 1; i <= n; i++) ty[i] = "?"
                cluster("?")
                for (i = 1; i <= n; i++) {
                    if (clu[i] == 1) ty[i] = "P"
                    else if (vendor == "Intel") ty[i] = "A"
                    else if (vendor == "AMD") ty[i] = "C"
                    else ty[i] = "G" ((clu[i] > 9) ? 9 : clu[i])
                }
            }
            # Intel Atom cores: E, or LP E without an L3 or clearly slower.
            p3 = 0
            for (i = 1; i <= n; i++) if (ty[i] == "P" && l3[i] == "1") p3 = 1
            for (i = 1; i <= n; i++) if (ty[i] == "A" && p3 && l3[i] == "0") ty[i] = "L"
            cluster("A")
            for (i = 1; i <= n; i++) if (ty[i] == "A") ty[i] = (clu[i] == 1) ? "E" : "L"

            split("P E L C G2 G3 G4 G5 G6 G7 G8 G9", order, " ")
            name["P"] = "P-core"; name["E"] = "E-core"; name["L"] = "LP E-core"; name["C"] = "c-core"
            for (k = 2; k <= 9; k++) name["G" k] = "core type " k
            for (o = 1; o <= 12; o++) {
                t = order[o]; list = ""; best = 0
                for (i = 1; i <= n; i++) {
                    if (ty[i] != t) continue
                    list = list " " cpu[i]
                    if (!best || key[i] > key[best] ||
                        (key[i] == key[best] && cpu[best] == 0 && cpu[i] != 0)) best = i
                }
                if (best) printf "%s|%s|%d\n", name[t], ranges(substr(list, 2)), cpu[best]
            }
        }')
}

# Pin the calling (sub)shell, and so all it starts, to one CPU: taskset,
# else busybox's taskset, else python3 (DSM 7 has python3; taskset is not
# guaranteed anywhere). Checked in /proc afterwards: pinned or not.
cpu_pinned() {
    [ "$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null)" = "$2" ]
}
pin_to_cpu() {
    local cpu="$1" pid="$BASHPID"
    case "$cpu" in ''|*[!0-9]*) return 1 ;; esac
    if command -v taskset >/dev/null 2>&1; then
        taskset -p -c "$cpu" "$pid" >/dev/null 2>&1
        cpu_pinned "$pid" "$cpu" && return 0
    fi
    if [ "$cpu" -lt 63 ] && command -v busybox >/dev/null 2>&1; then
        busybox taskset -p "$(printf '%x' $((1 << cpu)))" "$pid" >/dev/null 2>&1
        cpu_pinned "$pid" "$cpu" && return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import os, sys; os.sched_setaffinity(int(sys.argv[1]), [int(sys.argv[2])])' \
            "$pid" "$cpu" >/dev/null 2>&1
        cpu_pinned "$pid" "$cpu" && return 0
    fi
    return 1
}

# ------------------------------------------------------------------ CPU clock
#
# The CPU results get one short "CPU state" row under them:
#
#   CPU state:           4.80 GHz
#
# The highest CPU clock reached while the CPU test ran, across all cores and
# all samples, so a CPU held down by a power or clock limit shows it: a low
# single-core score at a low peak is a limit, at full boost it is something
# else. Read from cpufreq (scaling_cur_freq, else cpuinfo_cur_freq) of every
# CPU, and only without cpufreq from the "cpu MHz" lines of /proc/cpuinfo.
#
# The rule for readings that are not a measurement. Without cpufreq - in a VM
# and on a host without a cpufreq driver - "cpu MHz" is the fixed TSC or base
# clock: the same on every core and in every sample. And a table driver
# (acpi-cpufreq) on older kernels reports the P-state it asked for, not the
# clock it got; with turbo that is the base clock + 1 MHz, a marker, not a
# speed. A real measurement moves (cores differ, the clock rises from idle as
# the test starts) and lands on arbitrary kHz values. So the row is printed
# only when
#   - the readings changed at least once during the test, and
#   - the peak is not exactly one of the driver's own table frequencies
#     (scaling_available_frequencies, which only table drivers have).
# Readings that never change, table values, no reading and 0 print no row:
# better no row than a constant that reads like a boost clock. Single readings
# above the CPU's own top clock are skipped as glitches: the highest
# cpuinfo_max_freq of any CPU plus 5%, else 10 GHz (cpu_clock_cap). A
# skipped reading never becomes the peak, so the row can not show more than
# the CPU can do.
#
# Sampled twice a second, one awk per sample, so the sampler costs the score
# nothing measurable. It is its own row because the score database reads the
# "Single Core" and "Multi Core" rows, and "CPU state:" matches neither them
# nor the "CPU:" model row.

# Start sampling the CPU clock in the background; cpu_clock_stop ends it. The
# sampler also ends on its own when the bench does.
CPU_CLOCK_PID=""
CPU_CLOCK_FILE=""
cpu_clock_start() {
    local parent=$$ mult=1 pause=1 f files=() cap=10000000
    CPU_CLOCK_PID=""; CPU_CLOCK_FILE=""
    cap=$(cpu_clock_cap)
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
        [ -r "$f" ] && files+=("$f")
    done
    if [ ${#files[@]} -eq 0 ]; then
        for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_cur_freq; do
            [ -r "$f" ] && files+=("$f")
        done
    fi
    if [ ${#files[@]} -eq 0 ]; then
        grep -q '^cpu MHz' /proc/cpuinfo 2>/dev/null || return 0
        files=(/proc/cpuinfo); mult=1000
    fi
    # A sleep without fractions would turn 0.5 into a busy loop.
    sleep 0.01 2>/dev/null && pause=0.5
    CPU_CLOCK_FILE=$(mktemp 2>/dev/null) || { CPU_CLOCK_FILE=""; return 0; }
    (
        # Killed while asleep: end the sleep too, so nothing is left running.
        sp=""
        trap '[ -n "$sp" ] && kill "$sp" 2>/dev/null; exit 0' TERM
        hi=0 lo=0
        while kill -0 "$parent" 2>/dev/null; do
            # "<highest> <lowest>" in kHz over all cores of this sample.
            r=$(awk -v m="$mult" -v cap="$cap" '
                m == 1 || /^cpu MHz/ {
                    v = int($NF * m + 0.5)
                    if (v < 1 || v > cap) next
                    if (v > hi) hi = v
                    if (lo == 0 || v < lo) lo = v
                }
                END { if (hi > 0) printf "%d %d\n", hi, lo }' "${files[@]}" 2>/dev/null)
            h=${r% *}; l=${r#* }
            case "$h$l" in
                ''|*[!0-9]*) ;;
                *)
                    changed=0
                    [ "$h" -gt "$hi" ] && hi=$h && changed=1
                    { [ "$lo" -eq 0 ] || [ "$l" -lt "$lo" ]; } && lo=$l && changed=1
                    [ "$changed" = 1 ] && printf '%s %s\n' "$hi" "$lo" > "$CPU_CLOCK_FILE"
                    ;;
            esac
            sleep "$pause" 2>/dev/null &
            sp=$!
            wait "$sp" 2>/dev/null
            sp=""
        done
    ) &
    CPU_CLOCK_PID=$!
}

# Stop the sampler and set CPU_CLOCK to the peak as "4.80 GHz", or to nothing
# by the rule above. Called in the main shell, like gpu_clock_stop.
CPU_CLOCK=""
cpu_clock_stop() {
    local hi="" lo="" f
    CPU_CLOCK=""
    if [ -n "$CPU_CLOCK_PID" ]; then
        { kill "$CPU_CLOCK_PID"; wait "$CPU_CLOCK_PID"; } 2>/dev/null
    fi
    [ -n "$CPU_CLOCK_FILE" ] && read -r hi lo < "$CPU_CLOCK_FILE" 2>/dev/null
    [ -n "$CPU_CLOCK_FILE" ] && rm -f "$CPU_CLOCK_FILE"
    CPU_CLOCK_PID=""; CPU_CLOCK_FILE=""
    case "$hi$lo" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ "$hi" -ge 1 ] && [ "$hi" -le "$(cpu_clock_cap)" ] || return 0
    # Never changed: a static clock, not a measurement.
    [ "$hi" -ne "$lo" ] || return 0
    # The driver's own table value: what it asked for, not what it got.
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_available_frequencies; do
        [ -r "$f" ] || continue
        case " $(cat "$f" 2>/dev/null) " in
            *" $hi "*) return 0 ;;
        esac
    done
    CPU_CLOCK=$(awk -v k="$hi" 'BEGIN { printf "%.2f GHz", k / 1000000 }')
}

# Stop the sampler and add the "CPU state" row when there is a clock. No row
# when the timing check found the kernel's clocks off: the clock readings
# come from the same miscalibrated TSC rate (see "CPU timing check").
cpu_clock_row() {
    cpu_clock_stop
    [ -z "$CPU_TIMING_OFF" ] || CPU_CLOCK=""
    [ -n "$CPU_CLOCK" ] || return 0
    printf "CPU state: %s\n" "$CPU_CLOCK"
    add_row "CPU Benchmark Results" "CPU state" "$CPU_CLOCK"
}

# The highest cpuinfo_max_freq of any CPU plus 5% (kHz), the most a clock
# reading may say; 10 GHz without cpufreq or when that says more.
cpu_clock_cap() {
    local f v max=0
    for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq; do
        v=$(cat "$f" 2>/dev/null)
        case "$v" in ''|*[!0-9]*) continue ;; esac
        [ "$v" -gt "$max" ] && max=$v
    done
    max=$(( max + max / 20 ))
    { [ "$max" -gt 0 ] && [ "$max" -le 10000000 ]; } || max=10000000
    printf '%s' "$max"
}

# ----------------------------------------------------------- CPU timing check
#
# openssl speed counts the work done until a one-second alarm and divides it
# by the CPU time the process used. The kernel counts CPU time with its
# scheduler clock, which runs on the TSC at the rate the kernel calibrated at
# boot. A kernel that got that rate wrong counts a second of work as a
# fraction of a second and the score goes up by as much; the "cpu MHz"
# readings, TSC rate times APERF/MPERF, go up with it. Seen on DSM's 4.4
# kernels on Alder Lake-N: an N97 at Single 12329 / Multi 39911 and a CPU
# state of 9.99 GHz (about 2500 / 7700 and 3.6 GHz on newer kernels), an
# N100 at 2.4 times its usual scores.
#
# Two checks, each against a clock that does not depend on that rate:
#   - CPU time against wall time for a busy loop of about a second
#     (cpu_time_check), CPU time plus run-queue wait where schedstat has it,
#     so a loaded system is not a fault. On a working system they agree
#     within a few percent.
#     Off by more than half: openssl times by the wall clock (-elapsed), which
#     with one process per CPU on an idle system is the same measure, a Note
#     row gives the ratio, and there is no CPU state row.
#   - Wall time against the hardware clock (RTC) over the whole CPU test
#     (cpu_wall_check). Off by more than 2 s + 10%: no scores, an Error row
#     with both durations. No RTC: not checked.
CPU_TIMING_OFF=""
HASH_ELAPSED=""
CPU_RTC0=""
CPU_WALL0=""

# The RTC in whole seconds, read from the hardware on every read.
rtc_seconds() {
    local v
    v=$(cat /sys/class/rtc/rtc0/since_epoch 2>/dev/null)
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$v"
}

cpu_time_check() {
    local TIMEFORMAT='%3R %3U %3S' LC_ALL=C n=300000 try out st t pct
    CPU_TIMING_OFF=""; HASH_ELAPSED=""
    for try in 1 2 3; do
        # A busy loop in a subshell that reports its own schedstat (run time
        # and run-queue wait in ns) at the end, timed by bash's `time`.
        out=$( { time ( i=0; while [ "$i" -lt "$n" ]; do i=$((i + 1)); done
                        cat "/proc/$BASHPID/schedstat" 2>/dev/null ); } 2>&1 )
        st=$(printf '%s\n' "$out" | grep -E '^[0-9]+ [0-9]+ [0-9]+$' | tail -1)
        t=$(printf '%s\n' "$out" | grep -E '^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+ [0-9]+\.[0-9]+$' | tail -1)
        [ -n "$t" ] || return 0
        awk -v t="$t" 'BEGIN { split(t, a, " "); exit !(a[1] < 0.5) }' || break
        n=$(( n * 4 ))
    done
    # Percent of the wall time the kernel accounts for: run time plus wait
    # with schedstat, so a busy system does not count as a clock fault; CPU
    # time alone without it, and then only when the system is not loaded.
    pct=$(awk -v t="$t" -v st="$st" -v cpus="${THREADS:-1}" '
        BEGIN {
            split(t, a, " "); r = a[1]; c = a[2] + a[3]
            if (r < 0.5) exit
            # A kernel without schedstat data shows "0 0 0".
            if (split(st, b, " ") == 3 && b[1] > 0) {
                if (c / r > 1.5) printf "%d", c * 100 / r + 0.5
                else printf "%d", (b[1] + b[2]) / 1e9 * 100 / r + 0.5
                exit
            }
            getline l < "/proc/loadavg"; split(l, la, " ")
            if (c / r < 0.5 && la[1] + 0 >= cpus) exit
            printf "%d", c * 100 / r + 0.5
        }')
    case "$pct" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$pct" -lt 50 ] || [ "$pct" -gt 150 ]; then
        CPU_TIMING_OFF="kernel CPU time ran at ${pct}% of the wall clock"
        HASH_ELAPSED="-elapsed"
    fi
}

cpu_wall_start() {
    CPU_RTC0=$(rtc_seconds) || CPU_RTC0=""
    CPU_WALL0=$(date +%s 2>/dev/null)
}

# 1 and a message in CPU_WALL_ERROR when the wall clock and the RTC disagree.
CPU_WALL_ERROR=""
cpu_wall_check() {
    local rtc1 wall1 dr dw diff
    CPU_WALL_ERROR=""
    [ -n "$CPU_RTC0" ] && [ -n "$CPU_WALL0" ] || return 0
    rtc1=$(rtc_seconds) || return 0
    wall1=$(date +%s 2>/dev/null)
    case "$wall1" in ''|*[!0-9]*) return 0 ;; esac
    dr=$(( rtc1 - CPU_RTC0 )); dw=$(( wall1 - CPU_WALL0 ))
    [ "$dr" -ge 0 ] || return 0
    diff=$(( dw - dr )); [ "$diff" -lt 0 ] && diff=$(( -diff ))
    [ "$diff" -le $(( 2 + dr / 10 )) ] && return 0
    CPU_WALL_ERROR="system clock counted ${dw} s while the hardware clock (RTC) counted ${dr} s"
    return 1
}

run_cpu_benchmark() {
    printf "Running CPU benchmark...\n"
    cpu_clock_start
    cpu_wall_start
    cpu_time_check
    if [ -n "$CPU_TIMING_OFF" ]; then
        BENCH_INVALID="this system's kernel clock is off ($CPU_TIMING_OFF)"
        printf "WARNING: %s. The results of this run are not correct.\n" "$BENCH_INVALID"
    fi

    local have_openssl="no" hash_single hash_multi
    command -v openssl >/dev/null 2>&1 && have_openssl="yes"

    # Core types and pinning (see above). Non-hybrid: one type, the same
    # messages as before, only pinned.
    local pin="" pinned="no" hybrid="no" i summary="" note="" type_rows=() score
    cpu_core_types
    pin="${CT_PIN[0]}"
    [ -n "$pin" ] && ( pin_to_cpu "$pin" ) && pinned="yes"
    if [ ${#CT_LABEL[@]} -gt 1 ]; then
        hybrid="yes"
        for i in "${!CT_LABEL[@]}"; do
            summary="${summary:+$summary, }${CT_LABEL[$i]} ${CT_CPUS[$i]}"
        done
        printf "Hybrid CPU (%s): %s\n" "$CT_FROM" "$summary"
        if [ "$pinned" != "yes" ]; then
            printf "Single-core test unpinned: no taskset or python3 to pin it.\n"
            note="Single Core unpinned (no taskset or python3)"
        fi
    fi

    if [ "$have_openssl" = "yes" ]; then
        if [ "$hybrid" = "yes" ] && [ "$pinned" = "yes" ]; then
            printf "Running single-core test (%s, CPU %s)...\n" "${CT_LABEL[0]}" "$pin"
        else
            printf "Running single-core test...\n"
        fi
        if [ "$pinned" = "yes" ]; then
            hash_single=$(pin_to_cpu "$pin"; hash_score_single)
        else
            hash_single=$(hash_score_single)
        fi
        if [ -n "$hash_single" ] && [ "$hash_single" -gt 0 ]; then
            # One run on each other core type, pinned like the first.
            if [ "$hybrid" = "yes" ] && [ "$pinned" = "yes" ]; then
                for ((i = 1; i < ${#CT_LABEL[@]}; i++)); do
                    printf "Running single-core test (%s, CPU %s)...\n" "${CT_LABEL[$i]}" "${CT_PIN[$i]}"
                    score=$(pin_to_cpu "${CT_PIN[$i]}" &&
                        { hash_score_single 16384 || hash_score_single; })
                    [ -n "$score" ] && [ "$score" -gt 0 ] 2>/dev/null &&
                        type_rows+=("Single Core ${CT_LABEL[$i]}|$score")
                done
            fi
            printf "Running multi-core test (%s threads)...\n" "$THREADS"
            hash_multi=$(hash_score_multi)
        fi
        if [ -n "$hash_single" ] && [ "$hash_single" -gt 0 ] && \
           [ -n "$hash_multi" ] && [ "$hash_multi" -gt 0 ] && ! cpu_wall_check; then
            printf "CPU timing invalid: %s.\n" "$CPU_WALL_ERROR"
        BENCH_INVALID="the $CPU_WALL_ERROR"
            add_row "CPU Benchmark Results" "Error" "CPU timing invalid: $CPU_WALL_ERROR"
            CPU_TIMING_OFF="${CPU_TIMING_OFF:-wall clock}"
            cpu_clock_row
            return 0
        fi
        if [ -n "$hash_single" ] && [ "$hash_single" -gt 0 ] && \
           [ -n "$hash_multi" ] && [ "$hash_multi" -gt 0 ]; then
            CPU_SCORE_SINGLE=$hash_single
            CPU_SCORE_MULTI=$hash_multi
            # Guard against scheduler noise inverting the two.
            [ "$CPU_SCORE_MULTI" -lt "$CPU_SCORE_SINGLE" ] && CPU_SCORE_MULTI=$CPU_SCORE_SINGLE
            add_row "CPU Benchmark Results" "Single Core" "$CPU_SCORE_SINGLE"
            for i in "${type_rows[@]}"; do
                add_row "CPU Benchmark Results" "${i%|*}" "${i##*|}"
            done
            add_row "CPU Benchmark Results" "Multi Core" "$CPU_SCORE_MULTI"
            [ -n "$note" ] && add_row "CPU Benchmark Results" "Note" "$note"
            cpu_clock_row
            return 0
        fi
    fi

    # No arithmetic fallback any more (1.9.25): the bash loop measured bash,
    # not the CPU, and its scores reached the board. Without an openssl result
    # there is no CPU score, and the run is not submitted.
    if [ "$have_openssl" = "yes" ]; then
        printf "CPU test failed: openssl gave no result.\n"
        add_row "CPU Benchmark Results" "Error" "openssl gave no result"
        BENCH_INVALID="${BENCH_INVALID:-openssl gave no CPU result}"
    else
        printf "CPU test skipped: openssl is not installed.\n"
        add_row "CPU Benchmark Results" "Error" "openssl is missing: install it to test the CPU"
        BENCH_INVALID="${BENCH_INVALID:-openssl is missing, so the CPU was not tested}"
    fi
    cpu_clock_row
}

# ------------------------------------------------------------ system summary

# Same `grep -c` trap the PHYSICAL_CORES fallback below documents, in its other
# form: without nproc the fallback prints "0" for a /proc/cpuinfo that spells
# the field differently, and a zero here is not caught by ||. THREADS divides
# in the fallback multi-core score and bounds the worker loops, so a zero turns
# the run into "division by 0" or a silent no-worker pass reported as a result.
THREADS=$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null)
[ "${THREADS:-0}" -gt 0 ] 2>/dev/null || THREADS=1
CPU=$(cpu_display_name "$(grep -m1 "model name" /proc/cpuinfo | awk -F: '{print $2}')")
PHYSICAL_CORES=$(cat /sys/devices/system/cpu/cpu[0-9]*/topology/{core_cpus_list,thread_siblings_list} 2>/dev/null | sort -u | wc -l)
if [ "${PHYSICAL_CORES:-0}" -eq 0 ]; then
    # `grep -c` prints 0 and *also* exits 1 when it matches nothing, so a
    # plain `|| echo "$THREADS"` fallback appends a second line to the zero
    # rather than replacing it, leaving "0\n8" for the next -eq to choke on.
    PHYSICAL_CORES=$(grep -c 'core id' /proc/cpuinfo 2>/dev/null)
    [ "${PHYSICAL_CORES:-0}" -gt 0 ] 2>/dev/null || PHYSICAL_CORES="$THREADS"
fi
CORES_DISPLAY=$([ "$PHYSICAL_CORES" -eq "$THREADS" ] && echo "$PHYSICAL_CORES" || echo "$PHYSICAL_CORES ($THREADS threads)")
RAM=$(free -b 2>/dev/null | awk '/Mem:/ {printf "%.1fGB", $2/1024/1024/1024}')
[ -z "$RAM" ] && RAM=$(awk '/MemTotal/ {printf "%.1fGB", $2/1024/1024}' /proc/meminfo 2>/dev/null)
# Loader name and version, e.g. "Arc 26.09.26" or "Arx 26.09.26".
#
# A bare LVERSION could not tell the two apart, here or in the score database,
# which stores this row's value as it is, so the name goes in front of it.
#
# Arx writes its VERSION to /usr/arx, Arc to /usr/arc, so the file found says
# which loader it is. /usr/arc first, as Arc Control's loader-dir.lib.sh: Arx
# moves an /usr/arc into /usr/arx and removes it on every boot, so an
# /usr/arc/VERSION means Arc booted; a DSM moved from Arx to Arc keeps a stale
# /usr/arx, and reading that first named the loader "Arx 2.0.16" on a box
# running Arc 5.0.16. Earlier Arx builds wrote /usr/arc/VERSION like Arc and
# only set LLABEL="ARX", so a /usr/arc file is still checked for that label.
# Anything else counts as Arc, including a VERSION file with no LLABEL at all.
if [ -r /usr/arc/VERSION ]; then
    _lfile=/usr/arc/VERSION
else
    _lfile=/usr/arx/VERSION
fi
_lversion=$(grep '^LVERSION=' "$_lfile" 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
_llabel=$(grep '^LLABEL=' "$_lfile" 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
case "$_lfile:$_llabel" in
    /usr/arx/*|*:[aA][rR][xX]) _lname="Arx" ;;
    *)                         _lname="Arc" ;;
esac
if [ -n "$_lversion" ]; then
    ARC="${_lname} ${_lversion}"
else
    ARC="Unknown"
fi
MODEL=$(grep "unique" /etc.defaults/synoinfo.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
[ -z "$MODEL" ] && MODEL="Unknown"

# DSM version, e.g. "7.2.2-72806 Update 4". productversion/buildnumber are
# always present; smallfixnumber only exists once an update is installed.
DSM=""
if [ -r /etc.defaults/VERSION ]; then
    _major=$(grep '^productversion=' /etc.defaults/VERSION 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
    _build=$(grep '^buildnumber=' /etc.defaults/VERSION 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
    _fix=$(grep '^smallfixnumber=' /etc.defaults/VERSION 2>/dev/null | awk -F= '{print $2}' | tr -d '"' | xargs)
    if [ -n "$_major" ]; then
        DSM="$_major"
        [ -n "$_build" ] && DSM="${DSM}-${_build}"
        [ -n "$_fix" ] && [ "$_fix" != "0" ] && DSM="${DSM} Update ${_fix}"
    fi
fi
[ -z "$DSM" ] && DSM="Unknown"

KERNEL="$(uname -r)"
KERNEL_BUILDER=$(sed -n 's/^Linux version [^ ]* (\([^)]*@[^)]*\)).*/\1/p' /proc/version 2>/dev/null)
[ "$KERNEL_BUILDER" = "AuxXxilium@Xpenology" ] && KERNEL="${KERNEL} (${KERNEL_BUILDER})"
SYSTEM=$(grep -q 'hypervisor' /proc/cpuinfo && printf "virtual" || printf "physical")

printf "Arc Benchmark %s by AuxXxilium <https://github.com/AuxXxilium>\n\n" "$VERSION"

# Asked here, after detection but before any test runs: the GPU question
# needs list_gpus, and a question asked after a ten-minute storage test
# would be a question nobody is still sitting there to answer.
if [ "$INTERACTIVE" = "yes" ]; then
    run_prompts
    printf "\n"
fi

add_row "System Information" "CPU" "$CPU"
add_row "System Information" "Cores" "$CORES_DISPLAY"

if [ "$GPU_BENCH" = "yes" ]; then
    _gpu_index=0
    _gpu_total=$(list_gpus | grep -c .)
    while IFS='|' read -r _slot _vendor _model; do
        [ -n "$_vendor" ] || continue
        _gpu_index=$((_gpu_index + 1))
        if [ "$_gpu_total" -le 1 ]; then
            add_row "System Information" "GPU" "$_vendor ${_model:-GPU}"
        else
            add_row "System Information" "GPU ${_gpu_index}" "$_vendor ${_model:-GPU}"
        fi
    done < <(list_gpus)
fi

add_row "System Information" "RAM" "$RAM"
add_row "System Information" "Loader" "$ARC"
add_row "System Information" "Model" "$MODEL"
add_row "System Information" "DSM" "$DSM"
add_row "System Information" "Kernel" "$KERNEL"
add_row "System Information" "System" "$SYSTEM"

if [ "$STORAGE_BENCH" = "yes" ]; then
    if [ ! -d "$VOLUME" ]; then
        printf "Volume %s does not exist, skipping storage benchmark.\n" "$VOLUME"
        STORAGE_BENCH="no"
    else
        FILESYSTEM=$(df -T "$VOLUME" 2>/dev/null | awk 'NR==2 {print $2}')
        add_row "System Information" "Disk Path" "${VOLUME#/}"
        add_row "System Information" "Filesystem" "${FILESYSTEM:-Unknown}"
    fi
fi

# The JSON is written after every stage, not only at the end: a run that is
# stopped or dies partway then still leaves the results it did produce.
write_json

if [ "$STORAGE_BENCH" = "yes" ]; then
    printf "Starting Storage Test...\n"
    run_storage_test
    write_json
fi

if [ "$GPU_BENCH" = "yes" ]; then
    printf "Starting GPU Test...\n"
    run_gpu_benchmark
    write_json
fi

if [ "$CPU_BENCH" = "yes" ]; then
    printf "Starting CPU benchmark...\n"
    run_cpu_benchmark
    write_json
fi

# ----------------------------------------------------------------- results

# The console layout: one block per section, labels padded into a column.
# Shared by the terminal output and the submitted message, so what a user
# reads on screen is exactly what the score database receives.
format_results() {
    printf '%s' "$RESULT_ROWS" | awk -F'\t' '
        NF >= 3 {
            if ($1 != section) { if (section != "") printf "\n"; printf "%s:\n", $1; section = $1 }
            printf "  %-20s %s\n", $2 ":", $3
        }'
}

printf "\nAll benchmarks completed.\n"

if [ "$INTERACTIVE" = "yes" ]; then
    printf "\n"
    format_results
    prompt_submit
fi

# -------------------------------------------------------------- submission

SUBMITTED="no"
SUBMIT_ERROR=""

if [ -n "$BENCH_INVALID" ]; then
    printf "\nWARNING: The results are not correct: %s.\n" "$BENCH_INVALID"
    printf "They are not submitted. Times measured on this system are wrong, so its\n"
    printf "scores and speeds cannot be compared with other systems.\n"
    [ "$SUBMIT" = "yes" ] && SUBMIT_ERROR="not submitted: $BENCH_INVALID"
    SUBMIT="no"
fi

if [ "$SUBMIT" = "yes" ]; then
    if ! command -v jq >/dev/null 2>&1; then
        SUBMIT_ERROR="jq is not installed"
    elif ! command -v curl >/dev/null 2>&1; then
        SUBMIT_ERROR="curl is not installed"
    else
        printf "Submitting results...\n"
        formatted=$(format_results)
        hostname_val=$(cat /etc/hostname 2>/dev/null | xargs)
        display_name="${USERNAME}${hostname_val:+ @ ${hostname_val}}"
        printf -v message "Benchmark from %s\n---\nArc Benchmark %s\n\n%s" \
            "$display_name" "$VERSION" "$formatted"
        payload=$(jq -nc --arg c "$message" '{content: $c}')
        response=$(curl -s -H "Content-Type: application/json" -X POST -d "$payload" "$SUBMIT_URL" 2>&1)
        if printf '%s' "$response" | grep -q '"status":"sent"'; then
            SUBMITTED="yes"
        else
            SUBMIT_ERROR="${response:-no response from the score server}"
        fi
    fi
    if [ "$SUBMITTED" = "yes" ]; then
        printf "Results sent and added to https://arc.xpenology.tech/scores.\n"
    else
        printf "Submission failed: %s\n" "$SUBMIT_ERROR"
    fi
fi

write_json

exit 0
