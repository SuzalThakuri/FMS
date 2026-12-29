#!/bin/sh
# Builds FMS.app next to Package.swift.
set -eu
cd "$(dirname "$0")/.."
swift build -c release --product FMS
rm -rf FMS.app
mkdir -p FMS.app/Contents/MacOS FMS.app/Contents/Resources
cp .build/release/FMS FMS.app/Contents/MacOS/FMS
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns FMS.app/Contents/Resources/
cat > FMS.app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.fms.app</string>
<key>CFBundleName</key><string>FMS</string>
<key>CFBundleExecutable</key><string>FMS</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSMultipleInstancesProhibited</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force --sign - FMS.app
echo "Built $(pwd)/FMS.app"
