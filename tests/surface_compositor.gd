extends Node
## Lot L13 : contrat de la sortie de rendu réutilisée par les nuages runtime (L17).
## Vérifie que PGSurfaceCompositor compose un nuage opaque sur la surface et
## projette son ombre à l'opposé du soleil partagé (nord-ouest, 45°), avec une
## longueur physique (km) et non relative à la taille de l'image.

const SIZE := Vector2i(64, 32)
const SURFACE_GREY := 128


func _ready() -> void:
	call_deferred("_run")


func _texture(rd: RenderingDevice, data: PackedByteArray) -> RID:
	var format := RDTextureFormat.new()
	format.width = SIZE.x
	format.height = SIZE.y
	format.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	format.usage_bits = (
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
		| RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
	)
	return rd.texture_create(format, RDTextureView.new(), [data])


func _run() -> void:
	var gpu := PGGPUContext.new(SIZE)
	if gpu == null or gpu.rd == null:
		push_error("surface_compositor : pas de RenderingDevice")
		get_tree().quit(1)
		return
	var rd := gpu.rd
	var surface := PackedByteArray()
	surface.resize(SIZE.x * SIZE.y * 4)
	var clouds := PackedByteArray()
	clouds.resize(SIZE.x * SIZE.y * 4)
	clouds.fill(0)
	for i in range(SIZE.x * SIZE.y):
		surface[i * 4] = SURFACE_GREY
		surface[i * 4 + 1] = SURFACE_GREY
		surface[i * 4 + 2] = SURFACE_GREY
		surface[i * 4 + 3] = 255
	# Nuage opaque blanc de 4x4 cellules à l'équateur.
	for y in range(14, 18):
		for x in range(30, 34):
			var o := (y * SIZE.x + x) * 4
			clouds[o] = 255; clouds[o + 1] = 255; clouds[o + 2] = 255; clouds[o + 3] = 255
	var surface_rid := _texture(rd, surface)
	var clouds_rid := _texture(rd, clouds)
	var compositor := PGSurfaceCompositor.new(gpu)
	var output_rid := compositor.create_output_texture(SIZE)
	var ok := compositor.composite(surface_rid, clouds_rid, output_rid, SIZE, {
		"cloud_height_km": 6.0, "shadow_strength": 0.45,
	})
	gpu.sync_for_cpu("surface_compositor_test")
	var out := rd.texture_get_data(output_rid, 0)
	var failures: Array[String] = []
	if not ok or out.size() != SIZE.x * SIZE.y * 4:
		failures.append("composite() a échoué")
	else:
		var lum := func(x: int, y: int) -> int: return out[(y * SIZE.x + x) * 4]
		# Rayon déduit de la grille (cellules de 1 km²) : cellule équatoriale
		# ~1.25 km (est-ouest) x 0.80 km (nord-sud). Ombre à 6 km / tan(45°)
		# vers le sud-est : environ +3.4 colonnes et +5.3 lignes.
		if lum.call(31, 15) < 250:
			failures.append("le nuage opaque doit masquer la surface (%d)" % lum.call(31, 15))
		var shadow: int = lum.call(35, 21)
		if shadow > 80 or shadow < 60:
			failures.append("ombre attendue ~70 au sud-est du nuage, lu %d" % shadow)
		if lum.call(26, 10) != SURFACE_GREY:
			failures.append("aucune ombre ne doit tomber côté soleil (nord-ouest), lu %d" % lum.call(26, 10))
		if lum.call(5, 5) != SURFACE_GREY:
			failures.append("ciel clair : surface inchangée attendue, lu %d" % lum.call(5, 5))
	for rid in [surface_rid, clouds_rid, output_rid]:
		rd.free_rid(rid)
	gpu.cleanup()
	if failures.is_empty():
		print("✅ surface_compositor : composition et ombre portée conformes")
		get_tree().quit(0)
	else:
		for f in failures:
			push_error("❌ surface_compositor : " + f)
		get_tree().quit(1)
