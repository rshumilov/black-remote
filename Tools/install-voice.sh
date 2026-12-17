#!/bin/zsh
# Install one verified, signed, input-only driver. The caller must supply
# the CDHash from the matching release manifest on each Mac.
set -euo pipefail
[[ $# == 2 && -d "$1" && ! -L "$1" ]] || exit 64
sourcePath="$1:A"
digest="$2"
[[ "$sourcePath" = */BlackRemoteVoice.driver && "$digest" != *[^a-f0-9]* ]] || exit 64
[[ "${#digest}" == 40 ]] || exit 64
root=/Library/Audio/Plug-Ins/HAL
target="$root/BlackRemoteVoice.driver"
[[ ! -L "$root" && -d "$root" ]] || exit 65
req="anchor apple generic and identifier \"org.blackremote.community.voice\" and cdhash H\"$digest\""
/usr/bin/codesign --verify --strict --deep -R="$req" "$sourcePath"
if [[ -e "$target" || -L "$target" ]]; then
    [[ ! -L "$target" ]] && /usr/bin/codesign --verify --strict --deep -R="$req" "$target" || exit 66
    print "The matching driver is installed."
    exit 0
fi
for f in Info.plist MacOS/BlackRemoteVoice _CodeSignature/CodeResources; do
    [[ -f "$sourcePath/Contents/$f" && ! -L "$sourcePath/Contents/$f" ]] || exit 67
done
pid=$(/usr/bin/pgrep -x -u _coreaudiod coreaudiod)
[[ "$pid" != *[^0-9]* && "$pid" -gt 1 ]] || exit 68
# Pass a bounded installation command to Authorization Services. No script
# from a writable folder runs as root. Verify the copy before publishing it.
/usr/bin/osascript - "$sourcePath" "$req" "$pid" <<'OSA'
on run argv
    set src to quoted form of (item 1 of argv)
    set policy to quoted form of (item 2 of argv)
    set original to quoted form of (item 3 of argv)
    set cmd to "set -eu
umask 022
cd /Library/Audio/Plug-Ins/HAL
target=BlackRemoteVoice.driver
test ! -e \"$target\" && test ! -L \"$target\" || exit 66
stage=$(/usr/bin/mktemp -d .BlackRemoteVoice.XXXXXXXX)
bundle=\"$stage/$target\"
dest=\"$bundle/Contents\"
src=" & src & "/Contents
/bin/mkdir -m 755 -p \"$dest/MacOS\" \"$dest/_CodeSignature\"
/usr/bin/install -o root -g wheel -m 644 \"$src/Info.plist\" \"$dest/Info.plist\"
/usr/bin/install -o root -g wheel -m 644 \"$src/_CodeSignature/CodeResources\" \"$dest/_CodeSignature/CodeResources\"
/usr/bin/install -o root -g wheel -m 755 \"$src/MacOS/BlackRemoteVoice\" \"$dest/MacOS/BlackRemoteVoice\"
/usr/bin/codesign --verify --strict --deep -R=" & policy & " \"$bundle\"
/bin/mv -n \"$bundle\" \"$target\"
/bin/rmdir \"$stage\"
/usr/bin/codesign --verify --strict --deep -R=" & policy & " \"$target\"
if [ \"$(/usr/bin/pgrep -x -u _coreaudiod coreaudiod)\" = " & original & " ]; then
    /bin/kill -TERM " & original & "
fi"
    do shell script cmd with prompt "Install Black Remote Microphone and restart the Mac audio service." with administrator privileges
end run
OSA
/usr/bin/codesign --verify --strict --deep -R="$req" "$target"
print "Black Remote Microphone installed."
