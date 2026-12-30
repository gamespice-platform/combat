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
