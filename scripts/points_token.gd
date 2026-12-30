extends Control

const SHADOW_COLOR := Color(0.06, 0.14, 0.26, 0.28)
const EDGE_COLOR := Color(0.56, 0.33, 0.02, 1.0)
const RIM_COLOR := Color(0.88, 0.58, 0.05, 1.0)
const BODY_COLOR := Color(1.0, 0.76, 0.12, 1.0)
const FACE_COLOR := Color(1.0, 0.84, 0.26, 1.0)
const FACE_GLOW_COLOR := Color(1.0, 0.92, 0.55, 0.32)
const RING_COLOR := Color(0.76, 0.46, 0.03, 0.45)
const STAR_SHADOW_COLOR := Color(0.54, 0.29, 0.01, 0.30)
const STAR_COLOR := Color(0.67, 0.39, 0.02, 1.0)
const GLINT_COLOR := Color(1.0, 0.98, 0.88, 0.92)
const STAR_POINTS := 5


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	resized.connect(queue_redraw)
	queue_redraw()


func _draw() -> void:
	var center := size * 0.5
	var radius := minf(size.x, size.y) * 0.5 - 2.5
	if radius <= 0.0:
		return
	# Offsets are tuned for the 72x72 popup token and scale with its size.
	var unit := radius / 33.5
	var face_center := center + Vector2(0.0, -1.5) * unit

	_draw_disc(center + Vector2(0.0, 2.0) * unit, radius, SHADOW_COLOR)
	_draw_disc(center, radius, EDGE_COLOR)
	_draw_disc(
		center + Vector2(0.0, -0.8) * unit,
		radius - 3.0 * unit,
		RIM_COLOR
	)
	_draw_disc(
		center + Vector2(0.0, -1.5) * unit,
		radius - 5.6 * unit,
		BODY_COLOR
	)
	_draw_disc(
		face_center + Vector2(-1.8, -2.6) * unit,
		radius - 10.2 * unit,
		FACE_COLOR
	)
	_draw_disc(
		face_center + Vector2(-5.0, -6.5) * unit,
		radius - 16.5 * unit,
		FACE_GLOW_COLOR
	)
	draw_arc(
		face_center,
		radius - 9.2 * unit,
		0.0,
		TAU,
		56,
		RING_COLOR,
		maxf(1.0, 1.4 * unit),
		true,
	)

	var star_center := face_center + Vector2(0.0, 0.4) * unit
	var star_outer := radius * 0.46
	var star_inner := radius * 0.20
	draw_colored_polygon(
		_star_points(
			star_center + Vector2(0.0, 1.2) * unit, star_outer, star_inner
		),
		STAR_SHADOW_COLOR,
	)
	draw_colored_polygon(
		_star_points(star_center, star_outer, star_inner),
		STAR_COLOR,
	)

	_draw_disc(
		center + Vector2(-10.5, -13.0) * unit, 2.8 * unit, GLINT_COLOR
	)
	_draw_disc(
		center + Vector2(-4.6, -16.4) * unit, 1.25 * unit, GLINT_COLOR
	)


func _draw_disc(center: Vector2, radius: float, color: Color) -> void:
	if radius <= 0.0:
		return
	draw_circle(center, radius, color, true, -1.0, true)


func _star_points(
	center: Vector2, outer_radius: float, inner_radius: float
) -> PackedVector2Array:
	var points := PackedVector2Array()
	for index in range(STAR_POINTS * 2):
		var angle := -PI * 0.5 + float(index) * PI / float(STAR_POINTS)
		var point_radius := outer_radius if index % 2 == 0 else inner_radius
		points.append(center + Vector2(cos(angle), sin(angle)) * point_radius)
	return points
