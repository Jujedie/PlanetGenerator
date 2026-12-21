class_name PGPlanetPhysics
extends RefCounted

## Grandeurs physiques globales d'une planète rocheuse homogène, publiées dans
## les rapports et manifestes. Entrées : rayon en km, masse volumique en g/cm³.

const G := 6.67430e-11

static func mass_kg(radius_km: float, density_g_cm3: float) -> float:
	var radius_m := maxf(radius_km, 0.0) * 1000.0
	return (4.0 / 3.0) * PI * radius_m * radius_m * radius_m * maxf(density_g_cm3, 0.0) * 1000.0

## Gravité de surface en m/s².
static func surface_gravity(radius_km: float, density_g_cm3: float) -> float:
	var radius_m := maxf(radius_km, 0.0) * 1000.0
	if radius_m <= 0.0:
		return 0.0
	return G * mass_kg(radius_km, density_g_cm3) / (radius_m * radius_m)

## Vitesse de libération en km/s : sqrt(2 G M / R).
static func escape_velocity_km_s(radius_km: float, density_g_cm3: float) -> float:
	var radius_m := maxf(radius_km, 0.0) * 1000.0
	if radius_m <= 0.0:
		return 0.0
	return sqrt(2.0 * G * mass_kg(radius_km, density_g_cm3) / radius_m) / 1000.0

static func report(generation_params: Dictionary) -> Dictionary:
	var radius := float(generation_params.get("planet_radius", 150.0))
	var density := float(generation_params.get("planet_density", 5.51))
	var gravity := surface_gravity(radius, density)
	return {
		"radius_km": radius,
		"density_g_cm3": density,
		"surface_area_km2": 4.0 * PI * radius * radius,
		"mass_kg": mass_kg(radius, density),
		"surface_gravity_m_s2": gravity,
		"surface_gravity_g": gravity / 9.80665,
		"escape_velocity_km_s": escape_velocity_km_s(radius, density),
	}
