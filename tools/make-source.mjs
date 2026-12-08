#!/usr/bin/env node
// Génère une "source" au format AltStore (lue aussi par SideStore, Feather, ESign…)
// pointant vers l'IPA de la release GitHub courante.
// Usage : node tools/make-source.mjs <version> <build> <taille-ipa-octets> <owner/repo> > source.json
const [version, build, size, repo] = process.argv.slice(2);
if (!version || !build || !size || !repo) {
  console.error('Usage : make-source.mjs <version> <build> <size> <owner/repo>');
  process.exit(1);
}
const owner = repo.split('/')[0];
const downloadURL = `https://github.com/${repo}/releases/download/v${version}/StreamGrab.ipa`;
const iconURL = `https://raw.githubusercontent.com/${repo}/main/ios/StreamGrab/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`;
const date = new Date().toISOString();
const description = "Navigateur avec bloqueur de publicités qui détecte les flux vidéo (HLS, DASH, MP4) d'une page et les télécharge dans la qualité et les pistes audio choisies, pour les regarder hors ligne. Les contenus protégés par DRM ne sont pas pris en charge.";

const source = {
  name: 'StreamGrab',
  identifier: `com.streamgrab.source.${owner.toLowerCase()}`,
  subtitle: 'Téléchargeur de flux vidéo',
  website: `https://github.com/${repo}`,
  iconURL,
  tintColor: '#E50914',
  apps: [
    {
      name: 'StreamGrab',
      bundleIdentifier: 'com.streamgrab.app',
      developerName: owner,
      subtitle: 'Téléchargeur de flux vidéo',
      localizedDescription: description,
      iconURL,
      tintColor: '#E50914',
      category: 'utilities',
      // Format AltStore 2.0
      versions: [
        {
          version,
          buildVersion: String(build),
          date,
          localizedDescription: `Build ${build}`,
          downloadURL,
          size: Number(size),
          minOSVersion: '17.0'
        }
      ],
      // Champs "legacy" (AltStore 1.x, ESign, Feather, Scarlet…)
      version,
      versionDate: date,
      versionDescription: `Build ${build}`,
      downloadURL,
      size: Number(size),
      appPermissions: { entitlements: [], privacy: {} }
    }
  ],
  news: []
};
process.stdout.write(JSON.stringify(source, null, 2) + '\n');
