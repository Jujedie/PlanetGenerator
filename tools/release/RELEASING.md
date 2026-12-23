# Publier une version

Procédure du lot L15. Une version se publie sur trois sites : **GitHub** (release), **itch.io** (standalone) et **Godot Asset Library** (add-on). Les deux premiers sont automatisés par `.github/workflows/release.yml` ; la Godot Asset Library se remplit à la main.

## 1. Avant de tagger

1. Toutes les PR de la version sont fusionnées dans `main` et la CI (`tests`, `perf`) est verte.
2. La version est la même dans `addons/planet_generator/plugin.cfg`, `addons/planet_generator/runtime/addon_info.gd` (`VERSION`), `project.godot` (`config/version`), `export_presets.cfg` (`product_version`). Le workflow refuse le tag sinon.
3. `CHANGELOG.md` a une section `## X.Y.Z` (elle devient le texte de la release) et `addons/planet_generator/docs/CHANGELOG_ADDON.md` aussi.
4. Si un lot a changé ce que produit une même graine, `PGPlanetDescriptor.OUTPUT_REVISION` a été incrémenté.
5. Essai à blanc : le workflow `Release` se lance sur toute PR qui touche `tools/release/` ou `.github/workflows/release.yml` (ou à la main, onglet Actions). Il compile le natif, fabrique les archives, installe l'add-on dans un projet vierge, exporte le standalone, mais ne publie rien.

Vérification locale de l'archive de l'add-on (Godot 4.7 et un Vulkan, même logiciel) :

```bash
tools/release/package_addon.sh 4.0.0 dist addons/planet_generator/bin   # bin/ = bibliothèque native compilée, facultatif
GODOT_BIN=/chemin/godot tools/release/install_check.sh dist/planet-generator-addon-4.0.0.zip --native
```

## 2. Tag et GitHub

```bash
git tag -a v4.0.0 -m "Planet Generator 4.0.0"
git push origin v4.0.0
```

Le workflow crée une **release en brouillon** avec le standalone Windows, Linux x86_64 et Linux ARM64, l'archive de l'add-on, `SHA256SUMS.txt` et les notes tirées du changelog. Relire le brouillon, puis cliquer sur *Publish release*.

### Signature des fichiers

#### Attestation d'origine (tous les fichiers)

Sur un tag ou un lancement manuel, le workflow atteste l'origine de chaque archive (signature Sigstore, `actions/attest`), sans clé ni secret à gérer. Pour vérifier un fichier téléchargé, avec GitHub CLI :

```bash
gh attestation verify PlanetGenerator-X.Y.Z-windows-x86_64.zip --repo Jujedie/PlanetGenerator
```

Cette attestation n'est pas une signature Authenticode : Windows l'ignore. Les releases antérieures n'en ont pas.

#### Signature Windows (SignPath)

`PlanetGenerator.exe` et `pgnative.windows.x86_64.dll` (standalone et add-on) sont signés par SignPath sur un tag, si le compte est configuré. Sinon les étapes sont sautées et les fichiers partent non signés.

Une fois pour toutes :

1. Déposer le dossier sur <https://signpath.org/apply> et attendre l'accord. La politique demandée est dans `CODE_SIGNING_POLICY.md`, liée depuis le README et le site ; l'ajouter aussi à la page itch.io.
2. Dans SignPath : activer la double authentification, installer l'application GitHub de SignPath sur le dépôt, relier le projet au système de build « GitHub.com ».
3. Créer le projet de slug `PlanetGenerator`, une politique de signature de slug `release-signing` et la configuration d'artefact par défaut avec `tools/release/signpath/artifact-configuration.xml`.
4. Dans le dépôt : variable `SIGNPATH_ORGANIZATION_ID` et secret `SIGNPATH_API_TOKEN` (jeton d'un utilisateur autorisé à soumettre des demandes).
5. Retirer la mention « in preparation » de `CODE_SIGNING_POLICY.md` et du README à la première version signée.

À chaque tag, approuver la demande sur <https://app.signpath.io> dans l'heure. Passé ce délai le job échoue, sans rien publier : le relancer depuis l'onglet Actions. SmartScreen peut encore alerter tant que le fichier signé n'a pas assez de téléchargements.

## 3. itch.io

Une fois pour toutes :

1. Créer la page du jeu sur itch.io (textes et captures proposés dans `tools/release/storefront/itch.md`). Type : *Downloadable*, canaux `windows`, `linux` et `linux-arm64`.
2. Créer une clé d'API (itch.io → Settings → API keys) et l'ajouter comme **secret** du dépôt : `BUTLER_API_KEY`.
3. Ajouter la **variable** du dépôt `ITCH_TARGET` = `utilisateur/nom-de-la-page` (par exemple `jujedie/planet-generator`).

À chaque tag, le job `itch.io (butler)` pousse les canaux `windows`, `linux` et `linux-arm64`. Sans la variable `ITCH_TARGET`, le job affiche un avertissement et ne pousse rien ; sans le secret, il échoue avec un message clair. Pour (re)pousser sans nouveau tag : Actions > Release > *Run workflow* sur `main` (reconstruit les archives, ne touche pas à la release GitHub). Une relance d'un ancien run réutilise l'ancien fichier du workflow : préférer ce lancement manuel. Pousser à la main au besoin : `butler push dossier utilisateur/page:windows --userversion 4.0.0`.

## 4. Godot Asset Library

Pas d'API publique : formulaire sur <https://godotengine.org/asset-library/asset/submit> (compte Godot nécessaire ; une modification ultérieure d'un asset passe par la page *Edit* de l'asset). Valeurs proposées, détail dans `tools/release/storefront/asset_library.md` :

- **Repository host** : *Custom*, avec comme **Download URL** l'archive de la release GitHub `https://github.com/Jujedie/PlanetGenerator/releases/download/vX.Y.Z/planet-generator-addon-X.Y.Z.zip`. C'est la seule qui contient la bibliothèque native compilée (elle est ignorée par git, donc absente du zip automatique de GitHub). Alternative : *GitHub* avec le hash du commit taggé, sans bibliothèque native (le générateur retombe sur le GDScript, correct mais plus lent).
- **Godot version** : 4.7. **Version string** : X.Y.Z. **Category** : Tools. **License** : MIT.
- **Icon URL** : `https://raw.githubusercontent.com/Jujedie/PlanetGenerator/main/data/img/icon.png`.

Chaque nouvelle version : modifier l'asset (nouvelle version et nouvelle URL), l'équipe de modération valide.

## Contenu de l'archive de l'add-on

`addons/planet_generator/` sans `tests/` (`export-ignore` dans `.gitattributes`), avec `LICENSE` et, dans `bin/`, `libpgnative.linux.x86_64.so`, `libpgnative.linux.arm64.so`, `pgnative.windows.x86_64.dll` et `planet_generator_native.gdextension`. Pas de bibliothèque macOS : sur macOS, le générateur utilise le GDScript.

## Relancer une release (tag déplacé)

Tant que le brouillon n'est pas publié, on peut déplacer le tag sur un commit plus récent (`git tag -fa vX.Y.Z <commit> -m ...` puis `git push --force origin vX.Y.Z`) : le workflow se relance et met à jour le brouillon existant (fichiers remplacés, notes réécrites). Une release publiée ne se déplace pas : on sort une nouvelle version.

## Site GitHub Pages

Le dossier `site/` est publié sur <https://jujedie.github.io/PlanetGenerator/> par `.github/workflows/pages.yml`, à chaque modification fusionnée dans `main` (ou à la main avec « Run workflow »). Prérequis, une seule fois : Settings > Pages > Source = « GitHub Actions ». Chaque devlog interactif a son dossier (`site/devlog-X.Y.Z/index.html`) ; `site/index.html` est la page de présentation, avec un lien vers le plus récent.
