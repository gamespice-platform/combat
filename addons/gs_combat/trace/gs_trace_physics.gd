class_name GSTracePhysics
extends GSTrace

## Traces world geometry against Godot's 3D physics space.
##
## The backend a real game uses. Only world geometry goes through the physics server;
## entity hitboxes stay analytic — see [GSHitbox] for why that distinction is the
## whole point.

const CHANNEL := "combat.trace"

var _world: World3D = null


static func for_world(world: World3D) -> GSTracePhysics:
	# Not this class's own name. A script that names itself in an expression, loaded after
	# its base, cuts Godot 4.7.2's exit teardown short and leaks every script loaded before
	# it. See docs/gdscript-hazards.md, "A script that names itself".
	var trace := new()
	trace.bind(world)
	return trace


## Binds to a world. The [World3D] is kept; its space state is not.
##
## [b]A [PhysicsDirectSpaceState3D] must not be cached across frames.[/b] Godot
## invalidates it at every physics step, and a stale one either answers from the
## previous step or pushes an error — and lag compensation is precisely the case that
## queries after moving things, so a stale state there is a shot that hits where the
## victim used to be twice over. Fetching it per query is a property read.
func bind(world: World3D) -> void:
	if world == null:
		GSLog.warn(CHANNEL, "bound to a null world; every trace will miss")
		return
	_world = world


func bind_from_node(node: Node3D) -> void:
	if node == null or not node.is_inside_tree():
		GSLog.warn(CHANNEL, "bind_from_node() on a node outside the tree")
		return
	bind(node.get_world_3d())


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


func is_bound() -> bool:
	return _world != null
