#!/bin/bash
# Démarre Solo dans un simulateur d'iPhone et vérifie qu'elle ne se ferme pas toute seule.
# Résultats (captures, journaux, rapports de plantage) dans build/simulateur/.
set -uo pipefail
cd "$(dirname "$0")"
ROOT=$(pwd); OUT=$ROOT/build/simulateur; ID=local.sideloadlocal.app; LIBS=$OUT/libs
rm -rf "$OUT"; mkdir -p "$LIBS"
set -e
(cd core && IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release --target aarch64-apple-ios-sim --lib)
cp core/target/aarch64-apple-ios-sim/release/libsideload_core.a "$LIBS/"
bash Vendor/pancakerestore/Scripts/build-core.sh iphonesimulator
cp Vendor/pancakerestore/.build/core/iphonesimulator/lib*.a "$LIBS/"
xcodebuild -project SideloadLocal.xcodeproj -target SideloadLocal -configuration Release -sdk iphonesimulator ARCHS=arm64 \
  SUPPORTED_PLATFORMS="iphoneos iphonesimulator" LIBRARY_SEARCH_PATHS="$LIBS" CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  SYMROOT="$OUT/sym" OBJROOT="$OUT/obj" build > "$OUT/xcode.log" 2>&1 || { grep -E "error:|Undefined|ld:" "$OUT/xcode.log" | head -20; exit 1; }
APP=$OUT/sym/Release-iphonesimulator/SideloadLocal.app
DEVICE=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
d=json.load(sys.stdin)['devices']; r=sorted((k for k in d if 'iOS' in k and any('iPhone' in x['name'] for x in d[k])), key=lambda k:[int(x) for x in k.split('iOS-')[1].split('-')])
print([x['udid'] for x in d[r[-1]] if 'iPhone' in x['name']][0])")
set +e
xcrun simctl boot "$DEVICE"; xcrun simctl bootstatus "$DEVICE" -b > /dev/null
xcrun simctl install "$DEVICE" "$APP"
REPORTS=$HOME/Library/Logs/DiagnosticReports
FAILED=0
# $1 : nom de l'essai. L'app doit être encore là 20 secondes plus tard.
try() {
  PID=$(xcrun simctl launch --terminate-running-process "$DEVICE" $ID | awk '{print $2}')
  sleep 3; xcrun simctl io "$DEVICE" screenshot "$OUT/$1-3s.png" > /dev/null 2>&1
  sleep 17; xcrun simctl io "$DEVICE" screenshot "$OUT/$1-20s.png" > /dev/null 2>&1
  if kill -0 "$PID" 2>/dev/null; then echo "OK : $1"; else echo "error: Solo s'est fermée toute seule ($1)"; FAILED=1; fi
}
try "premier-lancement"
try "deuxieme-lancement"
echo -n "https://apps.altstore.io" | xcrun simctl pbcopy "$DEVICE"
try "lien-copie"
sleep 5
cp "$REPORTS"/SideloadLocal*.ips "$OUT/" 2>/dev/null
xcrun simctl spawn "$DEVICE" log show --last 3m --style compact --predicate 'process == "SideloadLocal"' > "$OUT/systeme.log" 2>/dev/null
for f in "$OUT"/*.ips; do [ -f "$f" ] && python3 - "$f" <<'P'
import json,sys
t=open(sys.argv[1]).read().split('\n',1)[1]; d=json.loads(t); im=d.get('usedImages',[])
print('error: PLANTAGE', d.get('exception'), d.get('termination'), json.dumps(d.get('asi'))[:600])
for th in d['threads']:
    if th.get('triggered'):
        for fr in th['frames'][:28]: print('error:  ', im[fr['imageIndex']].get('name'), fr.get('symbol','?')[:150], fr.get('sourceFile',''), fr.get('sourceLine',''))
P
done
exit $FAILED
