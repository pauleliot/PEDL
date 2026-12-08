# StreamGrab

Un « Internet Download Manager » de la vidéo, en deux versions :

- **App iOS (.ipa, sideload)** : navigateur intégré avec bloqueur de publicités, détection de tous les flux vidéo
  d'une page (HLS, DASH, MP4/WebM), choix de la qualité et des pistes audio, et un **gestionnaire de
  téléchargements façon Netflix** (vidéos disponibles hors ligne, reprise de lecture, choix de la langue dans le lecteur).
- **Extension Firefox** : même détection, téléchargement depuis le navigateur de bureau, assemblage local avec ffmpeg.wasm.

> Les contenus protégés par **DRM** (Widevine, PlayReady, FairPlay, CENC) sont détectés et **refusés**. Le chiffrement
> HLS AES-128 « simple » (clé publique dans la playlist) est pris en charge. Téléchargez uniquement ce que vous avez le droit de conserver.

## Arborescence

```
shared/detector/     Détecteur JS commun (hooks fetch/XHR, <video>, performance entries) + classification
firefox-extension/   Extension Firefox MV3 (background, popup, gestionnaire, parseurs HLS/DASH, tests vitest)
ios/                 App SwiftUI (XcodeGen : project.yml) + tests XCTest des parseurs
tools/               sync-shared.mjs (copie le détecteur + ffmpeg.wasm), build-blocklist.mjs (EasyList -> WebKit)
.github/workflows/   ios.yml (IPA non signé sur macOS) et firefox.yml (tests, lint, build, signature optionnelle)
```

## App iOS

### Obtenir l'IPA (sans Mac)

1. Pousser le dépôt sur GitHub (branche `main`).
2. Onglet **Actions** → workflow **iOS (.ipa)** → l'artefact `StreamGrab-unsigned-ipa` contient `StreamGrab-unsigned.ipa`.
3. Installer avec **Sideloadly** (Windows), **AltStore** ou **TrollStore** : ils re-signent l'IPA avec votre Apple ID.
   Avec un Apple ID gratuit, l'app expire au bout de 7 jours (AltStore la renouvelle automatiquement).

### Fonctionnement

| Brique | Implémentation |
|---|---|
| Navigateur | `WKWebView`, onglets, recherche, gestes avant/arrière (`Browser/`) |
| Bloqueur de pubs | `WKContentRuleList` compilées depuis EasyList + EasyPrivacy + Liste FR, liste blanche par site, blocage des pop-ups (`AdBlock/`) |
| Détection | `detector.js` injecté au `document_start` dans toutes les frames → `WKScriptMessageHandler` (`Detection/`) |
| Analyse | Parseurs HLS / DASH Swift, détection DRM, qualités, pistes audio, sous-titres (`Parsing/`) |
| HLS | `AVAggregateAssetDownloadTask` → `.movpkg` hors ligne avec les langues choisies (téléchargement en arrière-plan) |
| DASH | Segments téléchargés en parallèle avec point de reprise, puis remux passthrough `AVAssetReader/Writer` en MP4 multi-audio (groupe alterné) |
| MP4 | `URLSessionDownloadTask` en session d'arrière-plan, pause avec resume data |
| Bibliothèque | SwiftData, grille de vignettes, anneaux de progression, espace de stockage, lecture `AVPlayerViewController` (PiP, AirPlay, reprise) |

Les MP4 finaux (DASH et progressifs) sont dans **Fichiers → Sur mon iPhone → StreamGrab → StreamGrab**.
Les paquets HLS `.movpkg` restent internes à l'app (comme sur Netflix).

### Limites connues

- `AVAssetDownloadTask` ne fonctionne **pas sur le simulateur** : tester les téléchargements HLS sur un vrai appareil.
- Les flux chargés uniquement depuis un Web/Service Worker peuvent échapper au détecteur (WKWebView ne permet pas d'intercepter le réseau).
- DASH : seule la première `Period` est prise en compte ; les pistes WebM/VP9 ne sont pas proposées (AVFoundation ne les lit pas).
- Les flux en direct ne sont pas pris en charge.

### Développer sur Mac (optionnel)

```sh
node tools/sync-shared.mjs --no-vendor
node tools/build-blocklist.mjs        # facultatif
cd ios && xcodegen generate && open StreamGrab.xcodeproj
```

## Extension Firefox

Pré-requis : [Node.js 20+](https://nodejs.org).

```powershell
npm install
npm test            # tests des parseurs
npm run ext:run     # lance Firefox avec l'extension chargée
npm run ext:build   # produit dist/streamgrab-x.y.z.zip
```

Installation manuelle : `npm run sync`, puis `about:debugging` → **Ce Firefox** → **Charger un module temporaire** →
`firefox-extension/manifest.json`. Pour une installation permanente, signer l'extension (non listée) sur AMO :
définir les secrets `AMO_JWT_ISSUER` / `AMO_JWT_SECRET` dans le dépôt GitHub, le workflow s'en charge.

Utilisation : lancer la lecture de la vidéo, cliquer sur l'icône StreamGrab (le badge indique le nombre de flux),
choisir qualité et pistes audio, **Télécharger**. Le gestionnaire s'ouvre dans un onglet : gardez-le ouvert
pendant les téléchargements HLS/DASH (segments → OPFS → ffmpeg.wasm `-c copy` → dossier Téléchargements).

Limite : l'assemblage ffmpeg.wasm se fait en mémoire, au-delà d'environ 2 Go le fichier brut (.ts) est enregistré à la place
pour les flux à piste unique.
