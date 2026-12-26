#!/bin/sh
# Checks the plugins in a built app. The app's own signature covers them only as files, so
# `codesign --verify --deep` says nothing of how each program is signed, and notarization
# would be the first to complain.
#
#   Tools/check-plugins.sh <app> <architecture>...
#
# Each program has to be built for just these architectures, signed by whoever signed the
# app, under the hardened runtime and without get-task-allow, and it has to answer the
# app's greeting with the id its manifest gives. Its version, there and in the manifest,
# has to be the app's.
set -eu

app=$1
shift
plugins=$app/Contents/Resources/Plugins
fail() { echo "$1" >&2; exit 1; }
team() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")

count=0
for folder in "$plugins"/*/; do
    [ -f "$folder/plugin.json" ] || fail "No plugin.json in $folder"
    id=$(plutil -extract id raw -o - "$folder/plugin.json")
    program=$folder$(plutil -extract program raw -o - "$folder/plugin.json")
    [ "$id" = "$(basename "$folder")" ] || fail "$folder holds the plugin $id."
    own=$(plutil -extract version raw -o - "$folder/plugin.json")
    [ "$own" = "$version" ] || fail "$id has the version $own, not the app's, $version."
    [ -x "$program" ] || fail "No program at $program"
    [ -f "$folder$(plutil -extract logo raw -o - "$folder/plugin.json")" ] || fail "$id has no icon."
    mark=$(plutil -extract mark raw -o - "$folder/plugin.json" 2>/dev/null) || mark=
    [ -z "$mark" ] || [ -f "$folder$mark" ] || fail "$id has no mark."

    # lipo checks one architecture a call.
    for one in "$@"; do
        lipo "$program" -verify_arch "$one" || fail "$id is not built for $one."
    done
    [ "$(lipo -archs "$program" | wc -w)" -eq $# ] || fail "$id is built for more than $*."

    codesign --verify --strict --all-architectures "$program" || fail "$id is not signed properly."
    [ "$(team "$program")" = "$(team "$app")" ] || fail "$id is not signed by who signed the app."
    codesign -dv "$program" 2>&1 | grep -q 'flags=.*runtime' || fail "The hardened runtime is off in $id."
    # Notarization wants a timestamp; a build signed for this Mac alone has none.
    if codesign -dvv "$app" 2>&1 | grep -q '^Timestamp=' &&
        ! codesign -dvv "$program" 2>&1 | grep -q '^Timestamp='; then
        fail "$id was signed without a timestamp, which notarization refuses."
    fi
    if codesign -d --entitlements - "$program" 2>/dev/null | grep -q get-task-allow; then
        fail "$id has the get-task-allow entitlement, which notarization refuses."
    fi

    # Only what this Mac runs by itself: Rosetta may not be there.
    case " $* " in
    *" $(uname -m) "*)
        greeting='{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"api":1,"app":"'$version'","dataFolder":"/tmp"}}'
        answer=$(printf '%s\n' "$greeting" | "$program" | head -1)
        [ "$(printf '%s' "$answer" | plutil -extract result.id raw -o - -)" = "$id" ] ||
            fail "$id did not answer the greeting: $answer"
        [ "$(printf '%s' "$answer" | plutil -extract result.version raw -o - -)" = "$version" ] ||
            fail "$id did not answer with the app's version, $version: $answer"
        ;;
    esac
    count=$((count + 1))
done
[ "$count" -gt 0 ] || fail "No plugins in $plugins"
echo "Plugins checked: $count"
