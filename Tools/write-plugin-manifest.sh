#!/bin/sh
# Writes the manifest of a plugin that comes with the app, with the app's version in place
# of the 0.0.0 it has in the sources. A build phase of the Xcode project runs it, before the
# app is signed.
#
#   Tools/write-plugin-manifest.sh <plugin.json> <where to write it> <version>
set -eu

sed "s/^  \"version\": \"0\.0\.0\",\$/  \"version\": \"$3\",/" "$1" > "$2"
[ "$(plutil -extract version raw -o - "$2")" = "$3" ] || {
    echo "error: $1 has no line with the version 0.0.0 to replace." >&2
    exit 1
}
