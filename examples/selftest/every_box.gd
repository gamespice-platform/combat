extends GSTraceFlat
## What a flat world answers, worked out box by box: the reference the native walk is held to.


func _world_ray(from: Vector3, direction: Vector3, max_distance: float) -> GSHitbox.Hit:
	var best := GSHitbox.Hit.new()
	var nearest := max_distance
	if floor_y > -INF and direction.y < -0.000001:
		var down := (floor_y - from.y) / direction.y
		if down >= 0.0 and down <= nearest:
			nearest = down
			best = _make_hit(from + direction * down, Vector3.UP, down)
	for i in boxes.size():
		var t := _ray_aabb(from, direction, boxes[i], nearest)
		if t >= 0.0:
			nearest = t
			best = _make_hit(from + direction * t, _box_normal(boxes[i], from + direction * t), t)
			best.material = box_materials[i]
	return best


func line_of_sight(from: Vector3, to: Vector3) -> bool:
	var offset := to - from
	var distance := offset.length()
	return distance <= 0.0001 or not _world_ray(from, offset / distance, distance).ok()


static func _make_hit(
	point: Vector3,
	normal: Vector3,
	distance: float
) -> GSHitbox.Hit:
	var hit := GSHitbox.Hit.new()
	hit.point = point
	hit.normal = normal
	hit.distance = distance
	hit.blocked = true
	hit.group = GSHitGroup.GENERIC
	return hit


## Slab test. Returns the entry distance, or -1 for a miss or a farther hit.
##
## A ray starting inside a box returns 0 rather than the exit distance: a muzzle
## inside a wall is a shot that goes nowhere, and reporting the exit would let it out
## the far side.
static func _ray_aabb(
	from: Vector3,
	direction: Vector3,
	box: AABB,
	limit: float
) -> float:
	var t_min := 0.0
	var t_max := limit
	var box_end := box.position + box.size

	for axis in range(3):
		var d := direction[axis]
		var o := from[axis]

		if absf(d) < 0.000001:
			if o < box.position[axis] or o > box_end[axis]:
				return -1.0
			continue

		var inverse := 1.0 / d
		var t1 := (box.position[axis] - o) * inverse
		var t2 := (box_end[axis] - o) * inverse

		if t1 > t2:
			var swap := t1
			t1 = t2
			t2 = swap

		t_min = maxf(t_min, t1)
		t_max = minf(t_max, t2)

		if t_min > t_max:
			return -1.0

	return t_min


static func _box_normal(box: AABB, point: Vector3) -> Vector3:
	var centre := box.position + box.size * 0.5
	var offset := point - centre
	var half := box.size * 0.5

	var scaled := Vector3(
		offset.x / maxf(0.0001, half.x),
		offset.y / maxf(0.0001, half.y),
		offset.z / maxf(0.0001, half.z),
	)

	var axis := 0
	for i in range(1, 3):
		if absf(scaled[i]) > absf(scaled[axis]):
			axis = i

	var normal := Vector3.ZERO
	normal[axis] = signf(scaled[axis])
	return normal
