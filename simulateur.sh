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
# $1 : nom de l'essai ; le reste : options de l'app. Elle doit être encore là 12 secondes plus tard.
try() {
  NAME=$1; shift
  # Simulateur réglé sur les États-Unis, fuseau de Paris : le catalogue doit être français.
  PID=$(SIMCTL_CHILD_TZ=Europe/Paris xcrun simctl launch --terminate-running-process "$DEVICE" $ID "$@" -AppleLanguages "(fr)" | awk '{print $2}')
  sleep 12; xcrun simctl io "$DEVICE" screenshot "$OUT/$NAME.png" > /dev/null 2>&1
  set -- "$NAME"
  if kill -0 "$PID" 2>/dev/null; then echo "OK : $1"; else echo "error: Solo s'est fermée toute seule ($1)"; FAILED=1; fi
}
try "premier-lancement"
try "deuxieme-lancement"
echo -n "https://apps.altstore.io" | xcrun simctl pbcopy "$DEVICE"
try "lien-copie"
for SCREEN in store sources telegram restaurer fiche favoris bibliotheque reglages gps; do try "$SCREEN" -ecran $SCREEN; done
# Le catalogue de Restaurer doit vraiment se remplir.
JOURNAL="$(xcrun simctl get_app_container "$DEVICE" $ID data)/Library/Application Support/journal.log"
grep -h "Classement App Store" "$JOURNAL" | sed 's/^/JOURNAL /'
if grep -q "Classement App Store (all, fr).* apps en" "$JOURNAL"; then echo "OK : catalogue français"; else echo "error: le catalogue de Restaurer ne s'est pas chargé, ou pas pour la France"; FAILED=1; fi
# De faux identifiants doivent être refusés par Telegram : la connexion chiffrée marche donc vraiment.
grep -h "Essai Telegram" "$JOURNAL" | sed 's/^/JOURNAL /'
if grep -q "Essai Telegram : API_ID_INVALID" "$JOURNAL"; then echo "OK : Telegram répond"; else echo "error: la connexion à Telegram ne marche pas"; FAILED=1; fi
# Captures réduites, écrites dans le journal : on peut les relire sans télécharger l'artefact.
for f in "$OUT"/{lien-copie,store,sources,telegram,restaurer,fiche,favoris,bibliotheque,reglages,gps}.png; do
  sips -Z 900 -s format jpeg -s formatOptions 55 "$f" --out "${f%.png}.jpg" > /dev/null 2>&1 && echo "CAPTURE $(basename "$f" .png) $(base64 -i "${f%.png}.jpg" | tr -d '\n')"
done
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
