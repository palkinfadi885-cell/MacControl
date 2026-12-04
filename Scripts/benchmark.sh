#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
seconds=${1:-30}
case ${2:-modules} in
    modules) set -- --benchmark-fixture ;;
    empty) set -- --benchmark-fixture --benchmark-empty ;;
    *) printf '%s\n' 'Usage: benchmark.sh [SECONDS] [modules|empty]' >&2; exit 64 ;;
esac
app="$PWD/.build/Mac Control.app"
if [ ! -x "$app/Contents/MacOS/MacControlHost" ]; then
    printf '%s\n' 'Build the release first.' >&2
    exit 1
fi
scratch=$(mktemp -d)
gui=''
sleep_helper=''
battery_helper=''
cleanup() {
    for process in "$gui" "$sleep_helper" "$battery_helper"; do
        [ -z "$process" ] || kill "$process" 2>/dev/null || true
    done
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if [ -z "$gui" ] || ! kill -0 "$gui" 2>/dev/null; then break; fi
        sleep 0.1
    done
    for process in "$gui" "$sleep_helper" "$battery_helper"; do
        [ -z "$process" ] || kill -KILL "$process" 2>/dev/null || true
    done
    for process in "$gui" "$sleep_helper" "$battery_helper"; do
        [ -z "$process" ] || wait "$process" 2>/dev/null || true
    done
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
swiftc -O Scripts/measure-process.swift -o "$scratch/measure"
"$app/Contents/MacOS/MacControlHost" "$@" > "$scratch/gui.log" 2>&1 &
gui=$!
"$app/Contents/Library/LaunchServices/com.maccontrol.smartsleep.helper" --benchmark-fixture &
sleep_helper=$!
"$app/Contents/Library/LaunchServices/com.maccontrol.batterycare.helper" --benchmark-fixture &
battery_helper=$!
sleep 2
kill -0 "$gui" "$sleep_helper" "$battery_helper"
printf 'Application payload bytes: '
find "$app" -type f -exec stat -f '%z' {} + | awk '{ size += $1 } END { print size }'
"$scratch/measure" "$gui" "$seconds" > "$scratch/gui" &
measure_gui=$!
"$scratch/measure" "$sleep_helper" "$seconds" > "$scratch/sleep" &
measure_sleep=$!
"$scratch/measure" "$battery_helper" "$seconds" > "$scratch/battery" &
measure_battery=$!
wait "$measure_gui"
wait "$measure_sleep"
wait "$measure_battery"
for label in gui sleep battery; do
    printf '\n%s\n' "$label"
    cat "$scratch/$label"
done
