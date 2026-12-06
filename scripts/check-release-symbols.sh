#!/bin/bash
#
# check-release-symbols.sh — AC-32 (US-11): the Release build of the Example app carries
# no DEBUG-only DebugBridge code and no private selector strings.
#
#   scripts/check-release-symbols.sh                 build Example (Release + Debug control), check
#   scripts/check-release-symbols.sh <App.app|binary> check an existing build (e.g. from an Archive)
#   scripts/check-release-symbols.sh --list          print the deny-list and exit
#
# What is denied:
#   1. Type names declared inside `#if DEBUG` in Sources/TTBaseUIKit/Support/DebugBridge
#      (found by scanning the source, so a new debug-only type is covered without edits).
#      The built (unstripped) Release binary keeps every symbol, so `nm -U` sees them all.
#      An Archive is stripped: there only types with Swift metadata (classes, most structs)
#      still show in `strings`; a case-less enum of static funcs leaves no name. The default
#      mode (build Release) is therefore the stronger check; an Archive path is a second one.
#   2. Entries in scripts/release-denylist.txt (`string …` via strings, `import …` via nm -u).
#
# When it builds, it also builds Debug and requires the deny-list to HIT there. A check that
# finds nothing in Debug either proves nothing, so that case fails too.
#
# Exit: 0 clean · 1 a denied entry found in Release (or the Debug control found nothing) · 2 usage/build error.
# Builds use -derivedDataPath build/DerivedData and CODE_SIGNING_ALLOWED=NO; no device needed.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Sources/TTBaseUIKit/Support/DebugBridge"
DENY="$ROOT/scripts/release-denylist.txt"
DD="$ROOT/build/DerivedData"
PROJECT="$ROOT/TTBaseUIKitExample/TTBaseUIKitExample.xcodeproj"
SCHEME="TTBaseUIKitExample"
APPNAME="TTBaseUIKitExample.app"

debug_types() {
    # Prints every struct/class/enum/protocol/actor name declared under an `#if … DEBUG …` branch.
    find "$SRC" -name '*.swift' -print0 | xargs -0 awk '
        FNR == 1 { depth = 0; d = 0 }
        /^[ \t]*#if/    { depth++; if ($0 ~ /DEBUG/) { dbg[depth] = 1; d++ } else dbg[depth] = 0; next }
        /^[ \t]*#elseif/ { next }
        /^[ \t]*#else/  { if (dbg[depth] == 1) { d--; dbg[depth] = 2 } next }
        /^[ \t]*#endif/ { if (dbg[depth] == 1) d--; depth--; next }
        d > 0 && match($0, /(struct|class|enum|protocol|actor)[ \t]+[A-Za-z_][A-Za-z0-9_]*/) {
            s = substr($0, RSTART, RLENGTH); sub(/^[a-z]+[ \t]+/, "", s); print s
        }' | sort -u
}

# deny entries as "kind<TAB>text"
deny_list() {
    debug_types | sed 's/^/type	/'
    grep -vE '^[[:space:]]*(#|$)' "$DENY" | sed -E 's/^(string|import)[[:space:]]+/\1	/'
}

# Mach-O files inside an .app (main binary + embedded frameworks), or the single binary given.
machos() {
    if [ -d "$1" ]; then
        find "$1" -type f -perm -u+x ! -name '*.sh' | while read -r f; do
            file -b "$f" | grep -q 'Mach-O' && echo "$f"
        done
    else
        echo "$1"
    fi
}

# scan <app|binary> → prints "kind<TAB>text<TAB>file" per hit
scan() {
    local target="$1" tmp f kind text
    tmp="$(mktemp -d)"
    machos "$target" > "$tmp/bins"
    [ -s "$tmp/bins" ] || { echo "error: no Mach-O under $target" >&2; rm -rf "$tmp"; return 2; }
    while read -r f; do
        strings -a "$f" > "$tmp/s"
        nm -u "$f" 2>/dev/null | awk '{ print $NF }' > "$tmp/u"
        nm -U "$f" 2>/dev/null >> "$tmp/s"
        deny_list | while IFS='	' read -r kind text; do
            case "$kind" in
                type)   grep -qE "[0-9]${text}[A-Z_]|(^|[^A-Za-z0-9_])${text}([^A-Za-z0-9_]|$)" "$tmp/s" && printf '%s\t%s\t%s\n' "$kind" "$text" "$f" ;;
                string) grep -qF -- "$text" "$tmp/s" && printf '%s\t%s\t%s\n' "$kind" "$text" "$f" ;;
                import) grep -qxF -- "$text" "$tmp/u" && printf '%s\t%s\t%s\n' "$kind" "$text" "$f" ;;
            esac
        done
    done < "$tmp/bins"
    rm -rf "$tmp"
}

# The Example's pbxproj pins TTBaseUIKit from GitHub. A throwaway workspace that also lists
# this checkout makes Xcode use the local package (the code under test), without touching
# the Example project.
WS=""
workspace() {
    [ -n "$WS" ] && return 0
    WS="$(mktemp -d)/CheckRelease.xcworkspace"
    mkdir -p "$WS"
    cat > "$WS/contents.xcworkspacedata" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<Workspace version = "1.0">
   <FileRef location = "absolute:$ROOT"></FileRef>
   <FileRef location = "absolute:$PROJECT"></FileRef>
</Workspace>
XML
}

build() { # build <Release|Debug> → prints the .app path
    local cfg="$1" log="$ROOT/build/check-release-symbols-$1.log"
    mkdir -p "$ROOT/build"
    workspace
    xcodebuild -workspace "$WS" -scheme "$SCHEME" -configuration "$cfg" \
        -destination 'generic/platform=iOS' -derivedDataPath "$DD" \
        CODE_SIGNING_ALLOWED=NO build > "$log" 2>&1 \
        || { echo "error: $cfg build failed, see $log" >&2; return 2; }
    echo "$DD/Build/Products/$cfg-iphoneos/$APPNAME"
}

case "${1:-}" in
    -h|--help) awk 'NR > 2 && !/^#/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    --list)    deny_list | tr '\t' ' '; exit 0 ;;
esac

n=$(deny_list | wc -l | tr -d ' ')
echo "deny-list: $n entries ($(debug_types | wc -l | tr -d ' ') DEBUG-only types from source)"

control=""
if [ $# -ge 1 ]; then
    release="$1"
    [ -e "$release" ] || { echo "error: $release not found" >&2; exit 2; }
else
    echo "building Release…"; release="$(build Release)" || exit 2
    echo "building Debug (control)…"; control="$(build Debug)" || exit 2
fi

status=0
hits="$(scan "$release")" || exit 2
if [ -n "$hits" ]; then
    echo "FAIL: $release contains denied entries:"
    echo "$hits" | awk -F'\t' '{ printf "  %-6s %-40s %s\n", $1, $2, $3 }'
    status=1
else
    echo "OK: $release has none of the $n denied entries."
fi

if [ -n "$control" ]; then
    chits="$(scan "$control")" || exit 2
    c=$(printf '%s' "$chits" | grep -c . | tr -d ' ')
    if [ "$c" -eq 0 ]; then
        echo "FAIL: Debug control found nothing — the scan cannot tell Debug from Release."
        status=1
    else
        echo "control: Debug build hits $c entries (the scan does see DEBUG code):"
        echo "$chits" | awk -F'\t' '{ printf "  %-6s %s\n", $1, $2 }' | sort -u
    fi
fi
[ -n "$WS" ] && rm -rf "$(dirname "$WS")"
exit $status
