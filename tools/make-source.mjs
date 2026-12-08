#!/usr/bin/env node
// Génère une "source" au format AltStore (lue aussi par SideStore, Krava, Feather, ESign…).
// Même structure que les sources publiques courantes (ex. Movix) : JSON + IPA servis en raw
// depuis la branche "dist" du dépôt (pas de redirection).
// Usage : node tools/make-source.mjs <version> <build> <taille-ipa-octets> <owner/repo> > streamgrab-ios-source.json
const [version, build, size, repo] = process.argv.slice(2);
if (!version || !build || !size || !repo) {
  console.error('Usage : make-source.mjs <version> <build> <size> <owner/repo>');
  process.exit(1);
}
const owner = repo.split('/')[0];
const raw = `https://raw.githubusercontent.com/${repo}`;
const downloadURL = `${raw}/dist/StreamGrab.ipa`;
const iconURL = `${raw}/main/ios/StreamGrab/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`;
const date = new Date().toISOString().slice(0, 10);
const notes = `Version ${version} (build ${build}). Notes : https://github.com/${repo}/releases/tag/v${version}`;
const description = "Navigateur avec bloqueur de publicités qui détecte les flux vidéo (HLS, DASH, MP4) d'une page et les télécharge dans la qualité et les pistes audio choisies, pour les regarder hors ligne. Les contenus protégés par DRM ne sont pas pris en charge. L'IPA distribuée ici n'est pas signée : votre app d'installation la signe au moment de l'installation.";

const source = {
  name: 'StreamGrab',
  identifier: 'com.streamgrab.source',
  subtitle: 'Téléchargeur de flux vidéo.',
  description: 'Source de StreamGrab pour AltStore, SideStore et les apps compatibles. Ajoutez-la pour installer l\'application et recevoir ses mises à jour.',
  iconURL,
  website: `https://github.com/${repo}`,
  tintColor: '#E50914',
  apps: [
    {
      name: 'StreamGrab',
      bundleIdentifier: 'com.streamgrab.app',
      developerName: owner,
      subtitle: 'Téléchargeur de flux vidéo.',
      localizedDescription: description,
      iconURL,
      tintColor: '#E50914',
      appPermissions: { entitlements: [], privacy: {} },
      versions: [
        {
          version,
          buildVersion: String(build),
          date,
          localizedDescription: notes,
          downloadURL,
          size: Number(size),
          minOSVersion: '17.0'
        }
      ],
      version,
      versionDate: date,
      versionDescription: notes,
      downloadURL,
      size: Number(size),
      beta: false
    }
  ],
  news: []
};
process.stdout.write(JSON.stringify(source, null, 2) + '\n');
