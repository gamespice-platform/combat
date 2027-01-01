@tool
class_name GSHitbox
extends Node3D

## One region of an entity that a shot can land in, tested analytically.
##
## [b]Why these are not [Area3D]s.[/b] Lag compensation rewinds the world to where a
## client saw it, tests one ray, and puts it back. Doing that with physics areas means
## moving colliders, flushing the physics server, querying, and moving them back —
## once per shot per victim, on the server, at tick rate. Godot's physics server is
## also a frame behind for the first query after a move, which is exactly the
## situation lag compensation puts it in.
##
## So a hitbox here is a capsule or a box with a transform, and the intersection is
## fifteen lines of arithmetic against a ray. It costs nothing, it is exact, and — the
## part that matters — it gives the same answer on a client predicting the shot and on
## a server re-running it, which two physics queries with different flush states do
## not.
##
## The physics world is still consulted, once, for the terrain the ray might hit on
## the way. See [GSTracePhysics].

## The geometry, in GameSpice Sim.
static var _native: RefCounted = GSNativeHooks.make(&"GSSimCombatTrace", "no ray meets a hitbox")

## [member enabled] turned, or this box got another parent. For [GSHitboxSet], whose [member GSHitboxSet.revision] it moves.
signal altered()

enum Shape {
	## A capsule along local Y. The default; what a limb or a torso is.
	CAPSULE,
	## An axis-aligned box in local space.
	BOX,
	## A sphere at the origin, using [member radius].
	SPHERE,
}

## Which region this is, for [GSHitGroup]. Empty means
## [constant GSHitGroup.GENERIC].
@export var group: StringName = GSHitGroup.CHEST

@export var shape: Shape = Shape.CAPSULE

## Capsule and sphere radius.
@export_range(0.01, 10.0, 0.01) var radius: float = 0.2

## Capsule height, tip to tip, including the caps.
@export_range(0.02, 10.0, 0.01) var height: float = 0.6

## Box half-extents in local space.
@export var half_extents: Vector3 = Vector3(0.2, 0.3, 0.2)

## The named part of a body this region is (`head`, `legL`), for a host that cuts bodies apart. Empty: not a limb.
## Independent of [member group], which is about damage: two hitboxes can share a group and be different limbs.
@export var limb: StringName = &""

## An extra multiplier on top of the hit group's, for this hitbox specifically.
##
## For the case where two hitboxes share a group but not a value — a weak point on an
## otherwise ordinary torso.
@export_range(0.0, 10.0, 0.05) var damage_scale: float = 1.0

## Off means the hitbox is not tested at all. For a limb that has been destroyed, or
## for a pose in which it should not be reachable.
@export var enabled: bool = true:
	set(value):
		if enabled != value:
			enabled = value
			altered.emit()

## Priority when two hitboxes are hit at the same distance.
##
## Ties happen constantly with nested hitboxes: a head capsule inside a torso box
## shares a surface, and floating-point equality on the entry distance is common
## enough that leaving it to node order produces a game where headshots work about
## half the time. Higher wins.
@export_range(0, 100, 1) var precedence: int = 0

## The entity this belongs to, resolved once. Empty resolves to the nearest ancestor
## carrying a [GSHealth], which is what a player scene almost always wants.
@export var owner_ref: GSNodeRef = null

var _owner: Node = null


func _notification(what: int) -> void:
	if what == NOTIFICATION_PARENTED or what == NOTIFICATION_UNPARENTED:
		altered.emit()


## What a ray found. Returned by [method intersect_ray] and by [GSTrace].
class Hit extends RefCounted:
	## Distance along the ray, in metres. Negative means no hit.
	var distance: float = -1.0
	var point: Vector3 = Vector3.ZERO
	var normal: Vector3 = Vector3.ZERO
	var hitbox: GSHitbox = null
	var group: StringName = GSHitGroup.GENERIC

	## The hitbox's [member GSHitbox.limb], empty when it has none.
	var limb: StringName = &""

	## The entity that owns whatever was hit. Null for world geometry.
	var entity: Node = null

	## Set when the ray stopped on world geometry rather than on a hitbox. A shot
	## that hits a wall in front of a player must not damage the player, and the only
	## thing that distinguishes the two is this flag.
	var blocked: bool = false

	## Surface material id of a world hit, empty when the backend does not know.
	var material: StringName = &""

	## The physics body of a world hit, so a breakable pane can be hurt; null for a hitbox hit.
	var collider: Object = null

	## Set on a wall face from the reverse ray (muzzle inside the wall): the face is the far side, the thickness the distance from the muzzle.
	var inside_start: bool = false

	# hot-script: hook the stock trace is native; the flag asks once where it comes to rest. Per-tick work here: WRITE IT IN RUST.
	func ok() -> bool:
		return distance >= 0.0

	func _to_string() -> String:
		if not ok():
			return "Hit(none)"
		return "Hit(%.3fm %s%s)" % [
			distance,
			group,
			", blocked" if blocked else "",
		]


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	resolve_owner()


## Finds and caches the node this hitbox belongs to.
func resolve_owner() -> Node:
	if _owner != null and is_instance_valid(_owner):
		return _owner

	if owner_ref != null:
		_owner = owner_ref.resolve_or_null(self, "combat.hitbox")
		if _owner != null:
			return _owner

	# Nearest ancestor that has a GSHealth among its children. A player scene is
	# Player{GSHealth, Model{Hitbox...}}, so the hitbox is several levels below the
	# thing that owns the health, and "my parent" is the wrong answer more often than
	# it is the right one.
	var node: Node = get_parent()
	while node != null:
		for child in node.get_children():
			if child is GSHealth:
				_owner = node
				return _owner
		node = node.get_parent()

	_owner = get_parent()
	return _owner


func entity_owner() -> Node:
	return resolve_owner()


func effective_group() -> StringName:
	return group if group != &"" else GSHitGroup.GENERIC


## Intersects a world-space ray, returning the entry distance or -1.
##
## [param from] and [param direction] are world space; [param direction] must be unit
## length. [param max_distance] bounds the search.
##
## A ray that starts inside the shape meets it at distance zero: a muzzle inside someone's
## hitbox is a point-blank shot.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func intersect_ray(
	from: Vector3,
	direction: Vector3,
	max_distance: float
) -> Hit:
	var hit := Hit.new()
	if _native != null:
		_native.call(&"box_ray", self, from, direction, max_distance, hit)  # perf-lint: allow dynamic_call one native call for the whole query
	return hit


## Whether a sphere of [param sphere_radius] at [param centre] overlaps this hitbox.
##
## What splash damage uses. Approximated by expanding the hitbox rather than by an
## exact shape-shape test: the error is under a radius and splash falls off with
## distance anyway, and an exact capsule-sphere test would still be an approximation
## of a body.
func overlaps_sphere(centre: Vector3, sphere_radius: float) -> bool:
	return _native != null and _native.call(&"box_overlaps", self, centre, sphere_radius)  # perf-lint: allow dynamic_call one native call for the whole query


## The closest point on this hitbox to [param point], in world space.
func closest_point(point: Vector3) -> Vector3:
	if _native == null:
		return point
	return _native.call(&"box_closest", self, point)  # perf-lint: allow dynamic_call one native call for the whole query


func describe() -> Dictionary:
	return {
		"node": name,
		"group": String(effective_group()),
		"limb": String(limb),
		"shape": Shape.keys()[shape],
		"enabled": enabled,
		"scale": damage_scale,
		"precedence": precedence,
	}
