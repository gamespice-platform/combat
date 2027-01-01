@tool
class_name GSHitboxSet
extends Node3D

## Every [GSHitbox] belonging to one entity, tested as a unit.
##
## Sits above the hitboxes in the scene — usually on the model root, so the whole set
## follows the animation without anything having to keep transforms in step. Testing
## goes through here rather than through the individual boxes so that the tie-break
## between a head inside a torso is decided once, in one place, the same way on every
## machine.
##
## Registering with a [GSCombatManager] is what makes an entity shootable at all:
## the manager keeps the set list that a trace walks. An entity with hitboxes and no
## registration is invisible to every weapon in the game and nothing reports it, which
## is why [method register_with] logs when it finds no hitboxes.

const CHANNEL := "combat.hitboxes"

## The geometry, in GameSpice Sim.
static var _native: RefCounted = GSNativeHooks.make(&"GSSimCombatTrace", "no ray meets a hitbox set")

## The entity these belong to. Defaults to this node's parent.
@export var owner_ref: GSNodeRef = null

## Skip the whole set. For a dead body, a spectator, or an entity out of play.
@export var enabled: bool = true

## Radius of a sphere centred on this node that contains every hitbox.
##
## A cheap rejection before testing the boxes themselves. Set generously: too small
## silently drops hits, and the symptom is a weapon that misses from some angles.
@export_range(0.1, 50.0, 0.1) var bounds_radius: float = 1.5

## Vertical offset of that sphere's centre from this node, in local space.
@export var bounds_offset: Vector3 = Vector3(0.0, 0.9, 0.0)

## Rises when the boxes were collected again, or one was switched, freed or hung elsewhere. Not when a box moves or
## changes size: a crouch does that every tick.
var revision: int = 0

var _hitboxes: Array[GSHitbox] = []
var _owner: Node = null
var _manager: Node = null


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	refresh()


func _exit_tree() -> void:
	if _manager != null and is_instance_valid(_manager):
		_manager.call(&"unregister_hitboxes", self)
		_manager = null


## Re-collects the hitboxes below this node. Call after adding or removing one.
func refresh() -> void:
	_hitboxes.clear()
	_collect(self)
	revision += 1

	_owner = null
	if owner_ref != null:
		_owner = owner_ref.resolve_or_null(self, CHANNEL)
	if _owner == null:
		_owner = get_parent()


func _collect(node: Node) -> void:
	for child in node.get_children():
		if child is GSHitbox:
			_hitboxes.append(child)
			if not (child as GSHitbox).altered.is_connected(_on_box_altered):
				(child as GSHitbox).altered.connect(_on_box_altered)
		# Nested sets belong to a different entity — a turret mounted on a vehicle —
		# so the walk stops rather than stealing their boxes.
		if child is GSHitboxSet:
			continue
		_collect(child)


func _on_box_altered() -> void:
	revision += 1


func hitboxes() -> Array[GSHitbox]:
	_prune()
	return _hitboxes


## A box freed under the set is not announced; dropping it here keeps every query off it.
func _prune() -> void:
	for box in _hitboxes:
		if not is_instance_valid(box):
			_hitboxes.assign(_hitboxes.filter(is_instance_valid))
			revision += 1
			return


func entity_owner() -> Node:
	if _owner == null or not is_instance_valid(_owner):
		refresh()
	return _owner


## Registers with a [GSCombatManager] so traces can find this entity.
##
## [param manager] is typed as [Node] rather than as [GSCombatManager] only so that
## this file has no ordering requirement against it; the call is a plain method call
## either way.
func register_with(manager: Node, entity_id: int) -> void:
	if manager == null:
		return

	if _hitboxes.is_empty():
		refresh()

	if _hitboxes.is_empty():
		# Almost always a scene mistake: the set was added but the boxes were parented
		# somewhere else. Silence here means an entity nothing can shoot.
		GSLog.warn(
			CHANNEL,
			"hitbox set registered with no hitboxes under it",
			{"node": String(get_path()), "entity": entity_id}
		)

	_manager = manager
	manager.call(&"register_hitboxes", self, entity_id)


## The tightest hit among every enabled hitbox, or a miss.
##
## Nearest wins. Ties — which nested hitboxes produce constantly, because a head
## capsule inside a torso box shares a surface — go to the higher
## [member GSHitbox.precedence], then to the higher damage scale. Leaving the tie to
## child order gives a game where headshots land about half the time and nobody can
## say why.
# hot-script: hook the native shot path does this itself; the script is for an overridden trace or a direct call on an event. Per-tick work here: WRITE IT IN RUST.
func intersect_ray(
	from: Vector3,
	direction: Vector3,
	max_distance: float
) -> GSHitbox.Hit:
	var hit := GSHitbox.Hit.new()
	if _native != null:
		_native.call(&"set_ray", self, from, direction, max_distance, hit)  # perf-lint: allow dynamic_call one native call for the whole query
	return hit


## Whether any hitbox overlaps a sphere. What splash damage tests against.
# hot-script: hook the stock sets are tested in Rust; asked only for a subclass. Per-tick work here: WRITE IT IN RUST.
func overlaps_sphere(centre: Vector3, radius: float) -> bool:
	return _native != null and _native.call(&"set_overlaps", self, centre, radius)  # perf-lint: allow dynamic_call one native call for the whole query


## Whether [param point] is inside any enabled hitbox of this set.
##
## What [method GSCombatManager.pass_through_sets] asks of a shot's muzzle: a ray that
## starts inside a hitbox hits it at distance zero (see [GSHitbox]), so "does this body
## hold the muzzle" is the question that decides whether a shot can see past it at all.
func contains_point(point: Vector3) -> bool:  # hot-script: hook the stock sets are tested in Rust; asked only for a subclass. Per-tick work here: WRITE IT IN RUST.
	return overlaps_sphere(point, 0.0)


## The closest point on any hitbox to [param point], and its distance.
##
## Splash uses this rather than the entity origin so that a rocket beside someone's
## feet is not measured to the middle of their chest — the difference is most of a
## body's worth of falloff.
func closest_point(point: Vector3) -> Vector3:
	if _native == null:
		return bounds_centre()
	return _native.call(&"set_closest", self, point)  # perf-lint: allow dynamic_call one native call for the whole query


## Whether a ray could hit anything of this set: enabled, has hitboxes, crosses the bounds.
## [method intersect_ray] misses whenever this is false, and this allocates nothing.
func may_be_hit(from: Vector3, direction: Vector3, max_distance: float) -> bool:
	return _native != null and _native.call(&"set_may_be_hit", self, from, direction, max_distance)  # perf-lint: allow dynamic_call one native call for the whole query


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func bounds_centre() -> Vector3:
	return global_transform * bounds_offset


func describe() -> Dictionary:
	_prune()
	var boxes := []
	for box in _hitboxes:
		boxes.append(box.describe())

	return {
		"node": name,
		"enabled": enabled,
		"count": _hitboxes.size(),
		"bounds": bounds_radius,
		"hitboxes": boxes,
	}
