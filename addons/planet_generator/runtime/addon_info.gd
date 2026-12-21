class_name PGAddonInfo
extends RefCounted

## Planet Generator has a single code base (and one version number) since 4.0.0: the standalone
## application consumes this add-on like any host project.
const NAME := "Planet Generator"
const VERSION := "4.0.0"
## Kept for API v2 compatibility; identical to VERSION since the code bases merged.
const UPSTREAM_VERSION := VERSION
const TEMPLATE_VERSION := 1
const API_VERSION := 2
const MIN_GODOT_VERSION := "4.7"
const DEFAULT_OUTPUT_ROOT := "user://planet_generator/generated"
const PLUGIN_DIR := "res://addons/planet_generator"
