// Fonction Cloudflare Pages (gratuite) : fabrique la fiche d'installation d'une app signée
// par Solo. À copier dans le dossier « functions » du site, à côté des pages.
// Adresse à mettre dans Solo (Sideload › Réglages › Serveur d'installation) :
//   https://TON-SITE/manifest?bundleid={bundleid}&name={name}&version={version}&url={url}
// Rien n'est enregistré, et l'app elle-même ne passe jamais par ici.
const escape = (text) => text.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

export function onRequestGet({ request }) {
  const values = new URL(request.url).searchParams;
  const get = (key) => (values.get(key) || "").slice(0, 500);
  const [id, name, version, url] = ["bundleid", "name", "version", "url"].map(get);
  // Seulement une app servie par l'iPhone lui-même : ce site ne peut pas servir à en distribuer d'autres.
  if (!/^[A-Za-z0-9.-]+$/.test(id) || !/^http:\/\/127\.0\.0\.1:\d+\/[A-Za-z0-9/._-]+\.ipa$/.test(url)) {
    return new Response("Demande incorrecte", { status: 400 });
  }
  const body = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>${escape(url)}</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>${escape(id)}</string><key>bundle-version</key><string>${escape(version || "1.0")}</string><key>kind</key><string>software</string><key>title</key><string>${escape(name || id)}</string></dict>
</dict></array></dict></plist>`;
  return new Response(body, { headers: { "Content-Type": "application/xml; charset=utf-8", "Cache-Control": "no-store" } });
}
