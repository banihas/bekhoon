#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
APP=${1:-"$ROOT/Bekhoon.app"}
PROOF=${2:-"$ROOT/bekhoon-ui-click-proof.png"}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bekhoon-ui-click.XXXXXX")
trap 'rm -rf "$TMP"; pkill -TERM -f "$APP/Contents/MacOS/Bekhoon" 2>/dev/null || true' EXIT

/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" | grep -Fx '0.2.1' >/dev/null
open -n "$APP"
sleep 2
osascript -l JavaScript <<'JXA'
const se = Application('System Events');
const p = se.processes.byName('Bekhoon');
const w = p.windows()[0];
w.position = [484, 99];
p.frontmost = true;
JXA

read_tables() {
    osascript -l JavaScript 2>&1 <<'JXA'
const se = Application('System Events');
const p = se.processes.byName('Bekhoon');
function find(e) {
    let role = ''; try { role = e.role(); } catch (_) {}
    if (role === 'AXCheckBox' && e.title().includes('Tables')) {
        const pos = e.position(); const size = e.size();
        console.log([pos[0], pos[1], size[0], size[1], e.value()].join(' '));
        return true;
    }
    let children = []; try { children = e.uiElements(); } catch (_) {}
    for (const child of children) if (find(child)) return true;
    return false;
}
if (!find(p.windows()[0])) throw new Error('Tables control not found');
JXA
}

cat >"$TMP/click.m" <<'OBJC'
#import <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    CGPoint p = CGPointMake(strtod(argv[1], NULL), strtod(argv[2], NULL));
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGEventRef down = CGEventCreateMouseEvent(source, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent(source, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(down, kCGMouseEventClickState, 1);
    CGEventSetIntegerValueField(up, kCGMouseEventClickState, 1);
    CGEventPost(kCGHIDEventTap, down);
    usleep(80000);
    CGEventPost(kCGHIDEventTap, up);
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (source) CFRelease(source);
    return 0;
}
OBJC
clang "$TMP/click.m" -framework CoreGraphics -framework CoreFoundation -o "$TMP/click"

before=$(read_tables)
set -- $before
x=$1; y=$2; w=$3; h=$4; old=$5
"$TMP/click" "$(awk "BEGIN { print $x + $w / 2 }")" "$(awk "BEGIN { print $y + $h / 2 }")"
sleep 1
after=$(read_tables || true)
[ -n "$after" ] || { echo "Tables control disappeared after native click" >&2; exit 1; }
set -- $after
new=$5
[ "$new" != "$old" ] || { echo "Tables did not change after native click" >&2; exit 1; }
mkdir -p "$(dirname "$PROOF")"
screencapture -x "$PROOF"
printf 'native click passed: Tables %s -> %s; proof=%s\n' "$old" "$new" "$PROOF"
