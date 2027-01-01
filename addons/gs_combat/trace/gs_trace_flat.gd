class_name GSTraceFlat
extends GSTrace

## Traces world geometry against a list of analytic boxes and planes.
##
## The backend for a headless server, a self-test and a deterministic replay — none of
## which has a populated physics space, and the last of which must not depend on one:
## a physics query is a floating-point result from a solver whose internal state
## depends on what ran before it, and a replay that re-derives a different answer than
## the original is a reconciliation loop that never converges.
##
## The same reason GameSpice Player Controller ships [code]GSFpsFlatBody[/code]. This is not a
## toy: a deathmatch level made of boxes is a deathmatch level, and every self-test in
## this project runs against one.

## Ground plane height. Set to -INF for no ground.
var floor_y: float = -INF

## Axis-aligned solid boxes, in world space. Edit through [method add_box] and [method clear];
## after changing one directly, call [method repack] (a different count is noticed by [method prepare]).
var boxes: Array[AABB] = []

## Material id per box, parallel to [member boxes] (missing = none).
var box_materials: Array[StringName] = []

## [member boxes] as low then high corner each, what the native walk reads.
var _corners := PackedVector3Array()

## This world's bounding-volume hierarchy (GameSpice Sim), built on the first ray after the boxes change and read-only
## then; build it ([method prepare]) before worker threads share the trace. Null without the library: no box stops a ray.
var _bvh: Object = GSNativeHooks.make(&"GSSimFlatBvh", "a flat world's boxes stop no ray")
var _bvh_stale := true

## Held while the hierarchy is built, so worker threads that meet a stale one at the same moment
## build it once (two builds racing on one native object crash the process).
var _bvh_lock := Mutex.new()


static func with_floor(y: float = 0.0) -> GSTraceFlat:
	# Not this class's own name. A script that names itself in an expression, loaded after
	# its base, cuts Godot 4.7.2's exit teardown short and leaks every script loaded before
	# it. See docs/gdscript-hazards.md, "A script that names itself".
	var trace := new()
	trace.floor_y = y
	return trace


## Adds a solid box. Returns self, so a level is one chained expression.
func add_box(box: AABB, material: StringName = &"") -> GSTraceFlat:
	var b := box.abs()
	boxes.append(b)
	box_materials.append(material)
	_corners.append(b.position)
	_corners.append(b.position + b.size)
	_bvh_stale = true
	return self


## Adds a wall as a box of [param thickness] between two points on the XZ plane.
## A test level's building block: made by hand from [AABB]s, a wall easily ends up thin in the wrong axis.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func add_wall(
	from: Vector3,
	to: Vector3,
	height: float,
	thickness: float = 0.25
) -> GSTraceFlat:
	var half := thickness * 0.5
	var min_point := Vector3(
		minf(from.x, to.x) - half,
		minf(from.y, to.y),
		minf(from.z, to.z) - half,
	)
	var size := Vector3(
		absf(to.x - from.x) + thickness,
		height,
		absf(to.z - from.z) + thickness,
	)
	return add_box(AABB(min_point, size))


func clear() -> void:
	boxes.clear()
	box_materials.clear()
	_corners.clear()
	_bvh_stale = true


## Rebuilds the native walk's copy of [member boxes] after a direct edit.
func repack() -> void:
	_corners.clear()
	for b in boxes:
		_corners.append(b.position)
		_corners.append(b.position + b.size)
	_bvh_stale = true


## Builds the native hierarchy now if the boxes changed since it was built. Called by the first ray
## anyway; call it once after loading a level so worker threads never race to build it.
func prepare() -> void:
	if _bvh == null or not (_bvh_stale or _corners.size() != boxes.size() * 2):
		return
	_bvh_lock.lock()
	if _corners.size() != boxes.size() * 2:
		repack()
	if _bvh_stale:
		_bvh.build(_corners)
		_bvh_stale = false
	_bvh_lock.unlock()


## Whether the library that walks the boxes is loaded.
func is_native() -> bool:
	return _bvh != null


# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func _world_ray(
	from: Vector3,
	direction: Vector3,
	max_distance: float
) -> GSHitbox.Hit:
	var hit := GSHitbox.Hit.new()
	if _native != null:
		_native.call(&"world_ray", self, from, direction, max_distance, hit)  # perf-lint: allow dynamic_call one native call for the whole query
	return hit


## Every ray's world hit in one native call (struct-of-arrays): ray [code]k[/code] runs from
## [code]froms[k][/code] along [code]directions[k][/code] for at most [code]max_distances[k][/code].
## Returns [code]{kind: PackedByteArray (0 miss, 1 ground, 2 box), index: PackedInt32Array (the box, else -1),
## t: PackedFloat64Array (distance, else limit)}[/code], or {} without the library.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func world_rays_raw(
	froms: PackedVector3Array,
	directions: PackedVector3Array,
	max_distances: PackedFloat64Array
) -> Dictionary:
	if _bvh == null:
		return {}
	prepare()
	return _bvh.world_rays(floor_y, froms, directions, max_distances)


func describe() -> Dictionary:
	var out := super.describe()
	out["boxes"] = boxes.size()
	out["floor"] = "none" if floor_y == -INF else str(floor_y)
	return out
