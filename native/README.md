# Extension native de Planet Generator

Ce dossier contient la GDExtension C++ facultative du générateur (lot L7 du plan
parallèle). Elle remplace, à résultat identique à l'octet, les calculs CPU les
plus lents écrits en GDScript :

| Fonction GDScript | Équivalent natif |
|---|---|
| `PGDepartmentNormalizer.normalize()` | `src/department_normalizer.cpp` |
| `PGDepartmentNormalizer.build_surface_mask()` | `src/department_normalizer.cpp` |
| `PGPlanetIntegrityChecker._scan_department_topology()` | `src/integrity_checker.cpp` |
| `PGHierarchyBuilder._scan()` | `src/hierarchy_builder.cpp` |
| `PGHierarchyBuilder.build_land_from_graph()` (après résolution des paramètres) | `src/hierarchy_builder.cpp` |
| `PGHierarchyBuilder._build_sea_from_info_and_eligible()` | `src/hierarchy_builder.cpp` |
| `PGHierarchyBuilder._eligible_sea_units*()` | `src/hierarchy_builder.cpp` |

`consolidate_disconnected_undersized()` n'est utilisée que par un test et reste
en GDScript.

Le lot L11 ajoute la classe `PGNativeHydrology` (`PGNative.hydrology()`) :

| Fonction GDScript | Équivalent natif |
|---|---|
| `PGHydrologySolver.solve_surface_and_water()` (Priority-Flood, lacs, composantes d'eau) | `src/hydrology.cpp` |
| `PGHydrologySolver.accumulate_flow()` avec ordre Priority-Flood | `src/hydrology.cpp` |
| `PGDrainageBasins.condition_relief()` / `find_closed_lakes()` (creux comblés, lacs sans exutoire) | `src/drainage.cpp` |
| `PGFluvialErosion.erode()` / `erode_geo()` (FastScape + diffusion) | `src/erosion.cpp` (entrée Godot), `src/fluvial_core.cpp` (calcul, plusieurs fils) |

L'érosion GDScript n'existe que comme référence et repli : elle donne les mêmes
octets (génération complète 2507×1254 vérifiée) mais tourne environ 30 fois
plus lentement : 78 s contre 2,5 s à 2507×1254. Le test `tests/native_hydrology_parity.tscn` compare les deux
chemins sur des reliefs synthétiques et vérifie que le nombre de fils ne change
rien au relief (190 comparaisons).

## Chargement facultatif

La compilation dépose la bibliothèque et `planet_generator_native.gdextension`
dans `addons/planet_generator/bin/` (dossier ignoré par git). Au démarrage,
Godot charge l'extension si elle est présente ; `PGNative.admin()`
(`addons/planet_generator/runtime/native/pg_native.gd`) renvoie alors l'objet
natif, sinon `null`, et chaque fonction ci-dessus exécute son code GDScript.
Pour forcer le chemin GDScript : `PG_DISABLE_NATIVE=1`.

## Compiler

Prérequis : Python 3, `pip install scons`, un compilateur C++17 (GCC ou Clang
sous Linux, MSVC ou MinGW sous Windows).

```sh
git submodule update --init native/godot-cpp   # godot-cpp 10.0.1-stable
cd native
scons                                   # Linux x86_64
scons platform=windows                  # Windows x86_64 avec MSVC
scons platform=windows use_mingw=yes    # Windows x86_64 depuis Linux (MinGW)
```

La cible par défaut est `template_release` ; une même bibliothèque sert à
l'éditeur et aux projets exportés. Après une première compilation, rouvrir le
projet (ou lancer `godot --import`) pour que Godot enregistre l'extension.
La CI publie aussi les deux bibliothèques comme artefacts
(`pgnative-linux-x86_64`, `pgnative-windows-x86_64`).

## Garantir l'égalité à l'octet

Trois sources d'écart sont neutralisées dans `src/pg_common.h` :

- les `Dictionary` GDScript conservent l'ordre d'insertion, y compris après un
  `erase()`, et cet ordre décide de plusieurs départages : `OrderedMap` et
  `SmallOrderedMap` le reproduisent ;
- `Vector2` est en float 32 bits : les coordonnées restent des `godot::Vector2`
  et sont relues en double comme en GDScript ;
- `cos`, `sin`, `atan2` et `pow` : sous Linux, le moteur et l'extension
  utilisent la même libm ; ailleurs, l'extension délègue ces fonctions au moteur
  (`UtilityFunctions`). La compilation interdit les contractions FMA.

Le test `tests/native_admin_parity.tscn` compare les deux chemins sur des
cartes synthétiques (toutes les combinaisons d'options de normalisation, trois
jeux de paramètres de hiérarchie) puis sur deux générations complètes exportées
fichier par fichier. En CI il tourne avec `PG_REQUIRE_NATIVE=1` ; sans
bibliothèque il est ignoré.

## Mesures (2507×1254, graine 2577655122, océan 71 %, lavapipe)

| Étape | GDScript | Natif | Gain |
|---|---|---|---|
| Normalisation des départements terrestres | 938 ms | 49 ms | ×19 |
| Normalisation des départements marins | 1 847 ms | 68 ms | ×27 |
| Hiérarchies administratives (export) | 4 641 ms | 294 ms | ×16 |
| Hydrologie (Priority-Flood + accumulation, lot L11) | 3 722 ms | 271 ms | ×14 |
| Érosion FastScape, 12 pas (lot L11, rayon 500 km) | 77 837 ms | 2 481 ms | ×31 |

Les 27 fichiers exportés (hors JSON horodatés) sont identiques entre les deux
chemins. Script de mesure : `native/bench/admin_bench.gd`
(`godot --path . -s res://native/bench/admin_bench.gd`).

## Ajouter un module

Créer `src/<module>.cpp/.h`, exposer les méthodes dans une classe enregistrée
par `src/register_types.cpp`, appeler la classe depuis GDScript via `PGNative`
avec repli sur le code existant, et ajouter un cas au test de parité.
