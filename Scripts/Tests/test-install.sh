#!/bin/bash
# Drive install.sh the way the one-liner does (`… | bash`) against local disk
# images of a stub Lyte.app, with fake codesign, spctl, pgrep, mv and sw_vers,
# into a scratch destination: no network, no /Applications, and blind to any
# Lyte that is running. The script is a rendered copy of the installer all the
# author's Mac apps share (docs/RELEASING.md); a fix belongs there.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
install="$repo_root/install.sh"
source "$repo_root/Scripts/lib/assert.sh"
fixture="$(mktemp -d)"
mkdir -p "$fixture/bin" "$fixture/home" "$fixture/tmp"
dest="$fixture/home/Apps"
# The installer tells Launch Services of the stub; the test takes that back.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
trap '"$lsregister" -u "$dest/Lyte.app" >/dev/null 2>&1 || true; rm -rf -- "$fixture"' EXIT

# codesign accepts a bundle only against the exact Developer ID requirement
# naming the team the stub claims (Contents/team).
cat > "$fixture/bin/codesign" <<'EOF'
#!/bin/sh
[ "$1" = --verify ] || exit 90
requirement=""
target=""
for argument in "$@"; do
    case "$argument" in
        -R=*) requirement="${argument#-R=}" ;;
        -*) ;;
        *) target="$argument" ;;
    esac
done
team="$(cat "$target/Contents/team" 2>/dev/null)" || exit 1
[ "$requirement" = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\"" ]
EOF
# spctl accepts a stub whose Contents/source names its assessment source, and
# rejects one without.
cat > "$fixture/bin/spctl" <<'EOF'
#!/bin/sh
eval "target=\${$#}"
if [ -f "$target/Contents/source" ]; then
    echo "$target: accepted"
    echo "source=$(cat "$target/Contents/source")"
    exit 0
fi
echo "$target: rejected"
echo "source=Unnotarized Developer ID"
exit 3
EOF
# mv fails to put a staged copy in place when FAKE_MV_FAIL is set.
cat > "$fixture/bin/mv" <<'EOF'
#!/bin/sh
if [ -n "$FAKE_MV_FAIL" ]; then
    case "$1" in */.Lyte.app.incoming) echo "mv: fake failure" >&2; exit 1 ;; esac
fi
exec /bin/mv "$@"
EOF
# FAKE_RUNNING=Lyte is the installed copy, looked up by its path; any other
# value is a process looked up by name.
cat > "$fixture/bin/pgrep" <<'EOF'
#!/bin/sh
case "$1 $2" in
    "-f ^$FAKE_DEST/Lyte.app/Contents/") [ "$FAKE_RUNNING" = Lyte ] ;;
    "-x lyte-helperd") [ "$FAKE_RUNNING" = lyte-helperd ] ;;
    *) echo "unexpected: pgrep $*" >&2; exit 90 ;;
esac
EOF
cat > "$fixture/bin/sw_vers" <<'EOF'
#!/bin/sh
echo "$FAKE_MACOS"
EOF
chmod +x "$fixture/bin/"*

# make_image NAME APP: a disk image that holds APP.
make_image() {
    hdiutil create -quiet -volname Lyte -srcfolder "$(dirname "$2")" -fs HFS+ -format UDZO "$fixture/$1.dmg"
}
# make_app NAME TEAM SOURCE MARK: an image of a stub Lyte.app that
# Gatekeeper accepts from SOURCE, or rejects when SOURCE is "none".
make_app() {
    local app="$fixture/src/$1/Lyte.app"
    mkdir -p "$app/Contents/MacOS"
    printf '%s\n' "$2" > "$app/Contents/team"
    [[ "$3" == none ]] || printf '%s\n' "$3" > "$app/Contents/source"
    printf '%s\n' "$4" > "$app/Contents/mark"
    : > "$app/Contents/only-$4"
    plutil -create xml1 "$app/Contents/Info.plist"
    plutil -insert CFBundleShortVersionString -string "$4" "$app/Contents/Info.plist"
    make_image "$1" "$app"
}
notarized="Notarized Developer ID"
make_app v1 SD6N7Z8P9P "$notarized" v1
make_app v2 SD6N7Z8P9P "$notarized" v2
make_app foreign ABCDE12345 "$notarized" foreign
make_app rejected SD6N7Z8P9P none rejected
make_app unnotarized SD6N7Z8P9P "Developer ID" unnotarized
mkdir -p "$fixture/src/empty/Other.app"
make_image empty "$fixture/src/empty/Other.app"

# run_install IMAGE [VAR=VALUE…] [-- ARGUMENT…]: pipe install.sh into bash;
# output in $out.
out="$fixture/out"
run_install() {
    local image="$1" settings=()
    shift
    while [ $# -gt 0 ] && [ "$1" != -- ]; do settings+=("$1"); shift; done
    [ $# -eq 0 ] || shift
    env -i HOME="$fixture/home" TMPDIR="$fixture/tmp" PATH="$fixture/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        NO_COLOR=1 FAKE_DEST="$dest" FAKE_RUNNING="" FAKE_MACOS=15.0 FAKE_MV_FAIL="" \
        DMG_URL="file://$fixture/$image.dmg" DEST="$dest" ${settings[@]+"${settings[@]}"} \
        bash -s -- "$@" < "$install" > "$out" 2>&1
}
installed_mark() { cat "$dest/Lyte.app/Contents/mark"; }
no_leftovers() {
    [[ ! -e "$dest/.Lyte.app.incoming" && ! -e "$dest/.Lyte.app.outgoing" ]] \
        || fail "a staged or set-aside copy was left in $dest"
}
# refused IMAGE PATTERN [VAR=VALUE…]: install fails, says PATTERN, and v2 stays.
refused() {
    local image="$1" pattern="$2"
    shift 2
    refute run_install "$image" "$@"
    grep -q "$pattern" "$out" || fail "$image: expected \"$pattern\", got: $(cat "$out")"
    grep -qi "nothing was changed" "$out" || fail "$image: refusal does not say nothing changed"
    [[ "$(installed_mark)" == v2 ]] || fail "$image: the installed copy changed"
    [[ -e "$dest/Lyte.app/Contents/only-v2" ]] || fail "$image: the installed copy was altered"
    no_leftovers
}

# A signed, notarized release installs.
run_install v1 || fail "fresh install failed: $(cat "$out")"
[[ "$(installed_mark)" == v1 ]] || fail "fresh install did not land v1"
grep -q "Lyte v1 was installed in ~/Apps" "$out" || fail "no success line: $(cat "$out")"
no_leftovers

# An installed copy is replaced whole, never merged.
run_install v2 || fail "replacing install failed: $(cat "$out")"
[[ "$(installed_mark)" == v2 ]] || fail "v2 did not replace v1"
[[ ! -e "$dest/Lyte.app/Contents/only-v1" ]] || fail "v1's files survived the replace"
no_leftovers

# Another team's signature, or no notarization, changes nothing.
refused foreign "not signed with its Developer ID"
refused rejected "does not accept the downloaded Lyte"
refused unnotarized "does not accept the downloaded Lyte"
refused empty "holds no Lyte.app"

# Never while Lyte or its helper runs.
refused v1 "Lyte is open; quit it" FAKE_RUNNING=Lyte
refused v1 "helper is still running" FAKE_RUNNING=lyte-helperd
refute run_install v1 FAKE_MACOS=14.7
grep -q "needs macOS 15.0 or later" "$out" || fail "an old macOS was not refused: $(cat "$out")"
[[ "$(installed_mark)" == v2 ]] || fail "an old macOS changed the installed copy"

# A rename that fails puts back the copy that was installed.
refute run_install v1 FAKE_MV_FAIL=1
grep -q "the installed copy is untouched" "$out" || fail "a failed rename was not reported: $(cat "$out")"
[[ "$(installed_mark)" == v2 ]] || fail "a failed rename lost the installed copy"
no_leftovers

# A swap that died between its renames left the only copy aside: it returns,
# is put back again when this swap fails too, and is replaced when it succeeds.
/bin/mv "$dest/Lyte.app" "$dest/.Lyte.app.outgoing"
refute run_install v1 FAKE_MV_FAIL=1
[[ "$(installed_mark)" == v2 ]] || fail "the set-aside copy was not restored"
no_leftovers
/bin/mv "$dest/Lyte.app" "$dest/.Lyte.app.outgoing"
run_install v1 || fail "install after an interrupted swap failed: $(cat "$out")"
[[ "$(installed_mark)" == v1 ]] || fail "v1 did not install after an interrupted swap"
[[ ! -e "$dest/Lyte.app/Contents/only-v2" ]] || fail "the set-aside copy was merged in"
no_leftovers

# --uninstall removes the app, and never while Lyte or its helper runs.
refute run_install v1 FAKE_RUNNING=Lyte -- --uninstall
refute run_install v1 FAKE_RUNNING=lyte-helperd -- --uninstall
[[ "$(installed_mark)" == v1 ]] || fail "a refused uninstall changed the installed copy"
run_install v1 -- --uninstall || fail "uninstall failed: $(cat "$out")"
[[ ! -e "$dest/Lyte.app" ]] || fail "uninstall left Lyte.app"
no_leftovers

echo "install.sh tests PASSED"
