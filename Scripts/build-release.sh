#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
swift build -c release
bin_dir=$(swift build -c release --show-bin-path)
app="$PWD/.build/Mac Control.app"
helpers="$app/Contents/Library/LaunchServices"
staging="$PWD/.build/HelperConfigurations"
mkdir -p "$app/Contents/MacOS" "$helpers" "$staging"
cp Packaging/Info.plist "$app/Contents/Info.plist"
cp "$bin_dir/MacControlHost" "$app/Contents/MacOS/MacControlHost"
/usr/bin/strip -x "$app/Contents/MacOS/MacControlHost"

identity=${MACCONTROL_SIGNING_IDENTITY:--}
for mapping in 'SmartSleepHelper:smartsleep' 'BatteryCareHelper:batterycare'; do
    label="com.maccontrol.${mapping#*:}.helper"
    cp "$bin_dir/${mapping%:*}" "$helpers/$label"
    /usr/bin/strip -x "$helpers/$label"
    /usr/bin/codesign --force --options runtime --identifier "$label" --sign "$identity" "$helpers/$label"
done
/usr/bin/codesign --force --options runtime --sign "$identity" "$app"
/usr/bin/codesign --verify --deep --strict "$app"

details=$(/usr/bin/codesign -d --verbose=4 "$app" 2>&1)
if [ "$identity" = "-" ]; then
    opt=--cdhash
    value=$(printf '%s\n' "$details" | /usr/bin/sed -n 's/^CDHash=//p')
    printf '%s\n' "$value" | /usr/bin/grep -Eq '^[0-9a-f]{40}$'
else
    opt=--team
    value=$(printf '%s\n' "$details" | /usr/bin/sed -n 's/^TeamIdentifier=//p')
    printf '%s\n' "$value" | /usr/bin/grep -Eq '^[0-9A-Z]{10}$'
fi
for template in Packaging/com.maccontrol.*.helper.plist; do
    name=${template##*/}
    /usr/bin/sed "s/--cdhash/$opt/; s/@SIGNING_VALUE@/$value/" "$template" > "$staging/$name"
    /usr/bin/plutil -lint "$staging/$name"
done
printf '%s\n' "$app" "$staging"
