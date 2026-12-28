#!/bin/bash
# temporary: drives the File menu like a person would
dir=$(mktemp -d); mkdir -p dist/ui
echo "{\"primaryFolder\":\"$dir/rec\",\"remotePort\":18799,\"backupFolder\":\"$dir/bak\",\"channels\":[{\"id\":\"$(uuidgen)\",\"name\":\"Kick\",\"input\":1,\"output\":1,\"armed\":true},{\"id\":\"$(uuidgen)\",\"name\":\"Snare\",\"input\":2,\"output\":2,\"armed\":true}]}" > "$dir/settings.json"
open -n --env VSC_DEMO=1 --env VSC_SUPPORT_DIR="$dir" "dist/Virtual Soundchecker.app"; sleep 6
P='tell application "System Events" to tell process "VirtualSoundcheck"'
osa() { osascript -e "$1" 2>&1; }
shot() { screencapture -x "dist/ui/$1.png"; }
state() { sleep 1; python3 -c "import json;c=json.load(open('$dir/settings.json'));print('STATE','$1',c.get('projectPath'),[x['name'] for x in c['channels']],c.get('backupFolder') is not None,[p.split('/')[-1] for p in c.get('recentProjects',[])])"; }
osa 'tell application "System Events" to get name of every process whose background only is false'
osa "$P to set frontmost to true"
echo "UI menu:"; osa "$P to get name of every menu item of menu 1 of menu bar item \"File\" of menu bar 1"
key() { osa "tell application \"System Events\" to $1"; sleep 2; }
item() { osascript -e "$P" -e 'click menu bar item "File" of menu bar 1' -e 'delay 0.6' -e "click menu item \"$1\" of menu 1 of menu bar item \"File\" of menu bar 1" -e 'end tell' >/dev/null 2>&1 & sleep 4; }
sub() { osascript -e "$P" -e 'click menu bar item "File" of menu bar 1' -e 'delay 0.6' -e "click menu item \"$1\" of menu 1 of menu bar item \"File\" of menu bar 1" -e 'delay 0.6' -e "click menu item \"$2\" of menu 1 of menu item \"$1\" of menu 1 of menu bar item \"File\" of menu bar 1" -e 'end tell' 2>&1 & sleep 5; }
item "New Project…"; shot Ask; echo "UI windows:"; osa "$P to get name of every button of window 1"; key 'key code 53'; state "cancelled"
item "Save Project…"; shot Save; key 'keystroke "a" using command down'; key 'keystroke "CI Sunday"'; key 'key code 36'; state "saved"; find ~ -name 'CI Sunday*' -not -path '*/Library/*' 2>/dev/null
item "Save as Template…"; shot Template; key 'key code 36'; ls -l "$dir/Templates"
sub "New from Template" "CI Sunday"; shot FromTemplate; key 'keystroke "a" using command down'; key 'keystroke "CI Youth"'; key 'key code 36'; state "from template"
item "New Project…"; key 'keystroke "a" using command down'; key 'keystroke "CI Empty"'; key 'key code 36'; state "empty"; shot Empty
sub "Open Recent" "CI Sunday"; state "reopened"; shot Reopened
osa "$P to click menu bar item \"File\" of menu bar 1" & sleep 2; shot Menu; kill %1 2>/dev/null
pkill -9 -f -- '--watchdog'; pkill -9 -f 'MacOS/VirtualSoundcheck$'
sips -Z 1100 dist/ui/*.png >/dev/null
