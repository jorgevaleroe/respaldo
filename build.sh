#!/bin/bash
# Compila y empaqueta Respaldo.app en ./build: binario universal (Apple Silicon + Intel), firmado con el runtime
# reforzado (requisito de la notarización). Variables opcionales: VERSION=1.2.0 BUILD=42 SIGN_ID=<identidad>
# NOTARY_PROFILE=<perfil>: además la notariza Apple y deja build/Respaldo.zip listo para publicar. El perfil se crea una vez
# con `xcrun notarytool store-credentials <perfil>`.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-0.2.4}"
BUILD="${BUILD:-6}"
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Respaldo

APP=build/Respaldo.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Respaldo"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Avisos de licencia de lo que lleva dentro (zstd, BSD): obligatorios al redistribuir.
mkdir -p "$APP/Contents/Resources/Licencias"
cp Sources/CZstd/LICENSE "$APP/Contents/Resources/Licencias/zstd-LICENSE.txt"
cp LICENSE "$APP/Contents/Resources/Licencias/Respaldo-GPL-3.0.txt"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Respaldo</string>
  <key>CFBundleDisplayName</key><string>Respaldo</string>
  <key>CFBundleIdentifier</key><string>com.cerebro.respaldo</string>
  <key>CFBundleExecutable</key><string>Respaldo</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>__VERSION__</string>
  <key>CFBundleVersion</key><string>__BUILD__</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSDesktopFolderUsageDescription</key><string>Respaldo necesita leer tu Escritorio para hacer su copia de seguridad.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Respaldo necesita leer tus Documentos para hacer su copia de seguridad.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Respaldo necesita leer tus Descargas para hacer su copia de seguridad.</string>
</dict>
</plist>
PLIST
sed -i '' "s/__VERSION__/$VERSION/; s/__BUILD__/$BUILD/" "$APP/Contents/Info.plist"

# Con una identidad estable el Llavero no vuelve a preguntar tras cada compilación. Sin ella, firma ad-hoc.
IDS=$(security find-identity -v -p codesigning)
SIGN_ID="${SIGN_ID:-$(awk '/Developer ID Application/ {print $2; exit}' <<<"$IDS")}"
SIGN_ID="${SIGN_ID:-$(awk '/Apple Development/ {print $2; exit}' <<<"$IDS")}"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  # Para notarizar no vale otra firma: si falla, se para aquí.
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
elif [ -n "$SIGN_ID" ] && codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP" 2>/dev/null; then
  echo "Firmada con la identidad $SIGN_ID"
else
  codesign --force --options runtime --sign - "$APP"
  echo "Firmada ad-hoc (el Llavero preguntará tras cada compilación)"
fi
echo "Listo: $PWD/$APP"
codesign --verify --strict --verbose=1 "$APP" 2>&1 | tail -2
lipo -info "$APP/Contents/MacOS/Respaldo"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  ZIP=build/Respaldo.zip
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  # `submit --wait` puede terminar con código 0 aunque Apple la rechace: lo que decide es el grapado y spctl.
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  rm -f "$ZIP"
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"   # de nuevo: ahora con el visto bueno dentro
  echo "Notarizada: $PWD/$ZIP"
fi
