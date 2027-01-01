class_name GSTrace
extends RefCounted

## Where a shot goes. The single place a weapon asks "what did I hit".
##
## [b]Why this is an abstraction and not just a physics query.[/b] The same reason
## GameSpice Player Controller has [code]GSFpsBody[/code]: a headless server, a self-test and
## a deterministic replay all need to trace against a world, and only one of those
## three has a populated physics space. Subclass it and a game can trace against
## anything — a heightmap, a voxel grid, a set of analytic boxes — without weapons
## knowing.
##
## Subclasses implement [method _world_ray] only. The hitbox walk, the world-geometry
## precedence and the exclusion rules are here, because getting them wrong is how a
## shot damages a player through a wall and every backend would otherwise have to get
## them right independently.

## A hit nearer than this is not rechecked against the world, nor is the stretch of the reverse ray that close to the hit.
const WALL_RECHECK_MIN := 0.02

## The geometry, in GameSpice Sim.
static var _native: RefCounted = GSNativeHooks.make(&"GSSimCombatTrace", "no ray meets a hitbox")

## Layers world geometry lives on, for backends that have layers.
var collision_mask: int = 1

## Nodes whose hitboxes are never tested. The shooter, usually.
var exclude: Array = []

## Bodies the world query ignores, for backends that have RIDs.
var exclude_rids: Array[RID] = []

## Told of every ray: [code]call(from, direction, distance)[/code], [param distance] being the nearest hit or the full range.
## What lets dropped weapons be shot without the trace knowing about them.
var ray_observer: Callable = Callable()

## `func(collider) -> StringName`: the surface material of a world hit, for backends that have a collider.
var material_fn: Callable = Callable()

## `func(collider, shape_index) -> StringName`, asked before [member material_fn]: one static body built of many boxes names each box's material on its shape.
var material_shape_fn: Callable = Callable()

## Told of every splash query: [code]call(centre, radius)[/code].
var sphere_observer: Callable = Callable()


## The world-geometry hit, or a miss. Override this and nothing else.
##
## Must return the [i]nearest[/i] solid surface along the ray, with
## [member GSHitbox.Hit.blocked] set. Returning a farther one lets shots through
## walls; returning nothing at all makes every wall in the game transparent to
## gunfire, which is the failure this base class cannot detect for you.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func _world_ray(
	_from: Vector3,
	_direction: Vector3,
	_max_distance: float
) -> GSHitbox.Hit:
	return GSHitbox.Hit.new()


## Traces a ray against world geometry and a set of entities.
##
## Returns the nearest hit of either kind. A world hit that is nearer than every
## hitbox comes back with [member GSHitbox.Hit.blocked] set and no entity, which is
## how a caller tells "hit a wall" from "hit nobody" — the first should still spawn a
## decal and the second should not.
##
## [param direction] must be unit length; it is not normalised here because every
## caller already has a normalised aim vector and normalising twice per pellet of a
## twelve-pellet shotgun is measurable.
##
## A hitbox level with a wall surface loses to the wall, and a body met through a wall the ray
## started inside comes back as that wall, with [member GSHitbox.Hit.inside_start] set.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func ray(
	from: Vector3,
	direction: Vector3,
	max_distance: float,
	sets: Array[GSHitboxSet] = []
) -> GSHitbox.Hit:
	var hit := GSHitbox.Hit.new()
	if _native != null:
		_native.call(&"ray", self, from, direction, max_distance, sets, hit)  # perf-lint: allow dynamic_call one native call for the whole query
	return hit


## Whether nothing solid stands between two points.
##
## For interest management, for bot vision and for splash damage, which should not
## travel through a wall. Entity hitboxes deliberately do not block: a team-mate
## standing in a doorway does not stop an explosion.
func line_of_sight(from: Vector3, to: Vector3) -> bool:
	return _native != null and _native.call(&"line_of_sight", self, from, to)  # perf-lint: allow dynamic_call one native call for the whole query


## Every entity with a hitbox inside a sphere, nearest first.
##
## What splash damage is built on. [param require_line_of_sight] runs one
## [method line_of_sight] per candidate against its closest point, so a grenade on the
## other side of a wall does not damage through it.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func sphere_overlap(
	centre: Vector3,
	radius: float,
	sets: Array[GSHitboxSet] = [],
	require_line_of_sight: bool = true
) -> Array[GSHitboxSet]:
	var found: Array[GSHitboxSet] = []
	if _native != null:
		_native.call(&"sphere_overlap", self, centre, radius, sets, require_line_of_sight, found)  # perf-lint: allow dynamic_call one native call for the whole query
	return found


func describe() -> Dictionary:
	return {
		"backend": get_script().resource_path.get_file(),
		"mask": collision_mask,
		"excluded": exclude.size(),
	}
