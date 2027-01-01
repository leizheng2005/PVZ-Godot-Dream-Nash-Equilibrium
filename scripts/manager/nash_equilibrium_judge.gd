extends Node
## 仅负责均衡版的胜负判定，不控制角色、种植或出怪。

# 单位为游戏内秒。暂停不计时，倍速随游戏时间变化。
const REQUIRED_SECONDS := 2.0
const SAMPLE_INTERVAL := 0.20
# 防守能力与威胁的相对差距。0.6 允许两者的比值处于 0.4 至 2.5。
const MAX_RELATIVE_GAP := 0.60
const REFERENCE_ZOMBIE_HP := 270.0
const REFERENCE_PEA_DPS := 20.0 / 1.5
const REFERENCE_ZOMBIE_SPEED := 20.0
const REFERENCE_EAT_RATE := 100.0
const UI_FONT := preload("res://assets/fonts/方正少儿_GBK.ttf")

# 这些植物一次攻击的发射次数由动画决定，不能仅从射速读取。
const SHOTS_PER_ATTACK := {
	CharacterRegistry.PlantType.P008PeaShooterDouble: 2.0,
	CharacterRegistry.PlantType.P041GatlingPea: 4.0,
}

var game: MainGameManager
var enabled := false
var finished := false
var accumulated_seconds := 0.0
var valid_lanes: Array[int] = []
var lane_balanced: Dictionary = {}
var lane_defense: Dictionary = {}
var lane_threat: Dictionary = {}
var bullet_damage_cache: Dictionary = {}
var lane_bounds: Dictionary = {}
var sample_elapsed := 0.0
var hud: Label
var layer: CanvasLayer


func setup(main_game: MainGameManager) -> void:
	game = main_game
	# 没有有限旗帜进度的特殊模式继续使用原有规则。
	if (game.game_para.monster_mode == ConstLevelData.E_MonsterMode.Null
		or game.game_para.is_zombie_mode or game.game_para.is_pot_mode
		or game.game_para.game_round < 1):
		return

	# 草地、水池和屋顶都计入。没有格子的路线才跳过。
	for lane in range(game.plant_cell_manager.all_plant_cells.size()):
		var cells: Array = game.plant_cell_manager.all_plant_cells[lane]
		if cells.is_empty():
			continue
		valid_lanes.append(lane)
		var left := INF
		var right := -INF
		for cell: PlantCell in cells:
			left = minf(left, cell.global_position.x)
			right = maxf(right, cell.global_position.x)
		lane_bounds[lane] = Vector2(left, right)

	if valid_lanes.is_empty():
		push_warning("均衡判定没有有效路线，本关无法累计均衡时间。")
	enabled = true
	_create_hud()


## 简化能力模型的近似匹配。双方都需要有实际能力。
static func is_lane_balanced(defense: float, threat: float) -> bool:
	if defense <= 0.0 or threat <= 0.0:
		return false
	return absf(defense - threat) / maxf(defense, threat) <= MAX_RELATIVE_GAP + 0.00001


func _process(delta: float) -> void:
	if not enabled or finished or game.main_game_progress != MainGameManager.E_MainGameProgress.MAIN_GAME:
		return
	sample_elapsed += delta
	if sample_elapsed < SAMPLE_INTERVAL:
		return
	var elapsed := sample_elapsed
	sample_elapsed = 0.0
	if _sample_lanes():
		accumulated_seconds = minf(REQUIRED_SECONDS, accumulated_seconds + elapsed)
		if is_equal_approx(accumulated_seconds, REQUIRED_SECONDS):
			accumulated_seconds = REQUIRED_SECONDS
	_update_hud()
	if accumulated_seconds >= REQUIRED_SECONDS:
		_finish(true)


func _sample_lanes() -> bool:
	var all_balanced := not valid_lanes.is_empty()
	for lane in valid_lanes:
		var zombies: Array = []
		var threat := 0.0
		for zombie in game.zombie_manager.all_zombies_2d[lane]:
			if not is_instance_valid(zombie) or zombie.is_queued_for_deletion() or zombie.is_death:
				continue
			zombies.append(zombie)
			threat += _zombie_threat(zombie, lane)

		var offense := 0.0
		var extra_armor := 0.0
		var foremost_defender_x := INF
		# 三线射手按相邻路线分配能力，其他植物先按所在路线估算。
		for plant_lane in valid_lanes:
			for cell: PlantCell in game.plant_cell_manager.all_plant_cells[plant_lane]:
				for plant in cell.plant_in_cell.values():
					if not is_instance_valid(plant) or plant.is_death or plant.is_queued_for_deletion() or plant.is_sleeping:
						continue
					var reaches_lane: bool = plant_lane == lane or (
						plant.plant_type == CharacterRegistry.PlantType.P019ThreePeater and absi(plant_lane - lane) == 1
					)
					if not reaches_lane or not _has_zombie_ahead(zombies, plant.global_position.x):
						continue
					var power := _plant_offense(plant)
					offense += power
					if power > 0.0:
						foremost_defender_x = minf(foremost_defender_x, plant.global_position.x)
					if plant_lane == lane:
						# 超过普通植物的生命值可提供额外阻挡时间。
						extra_armor += maxf(0.0, float(plant.hp_component.get_all_hp()) - 300.0)

		# 阻挡只能增强已有输出，单靠坚果或阳光植物不算防守能力。
		var defense := offense + minf(offense * 0.5, extra_armor / (REFERENCE_EAT_RATE * (REFERENCE_ZOMBIE_HP / REFERENCE_PEA_DPS)))
		var passed_defenders := false
		for zombie: Zombie000Base in zombies:
			if zombie.global_position.x < foremost_defender_x - 12.0:
				passed_defenders = true
				break
		var balanced := not passed_defenders and is_lane_balanced(defense, threat)
		lane_defense[lane] = defense
		lane_threat[lane] = threat
		lane_balanced[lane] = balanced
		all_balanced = all_balanced and balanced
	return all_balanced


func _has_zombie_ahead(zombies: Array, plant_x: float) -> bool:
	for zombie: Zombie000Base in zombies:
		if zombie.global_position.x >= plant_x - 12.0:
			return true
	return false


## 以普通豌豆的名义持续输出为 1，读取现有子弹伤害和攻击间隔。
func _plant_offense(plant: Plant000Base) -> float:
	if plant is Plant005PotatoMine and not plant.is_prepare_end:
		return 0.0
	if plant is Plant007Chomper and plant.is_chewing:
		return 0.0
	var attack := plant.get_node_or_null(^"AttackComponent")
	if attack is AttackComponentBulletBase and attack.is_enabling:
		var damage := _bullet_damage(attack.attack_bullet_type)
		var shots: float = SHOTS_PER_ATTACK.get(plant.plant_type, 1.0)
		return damage * shots / maxf(0.1, attack.attack_cd) / REFERENCE_PEA_DPS
	# 一次性爆发按有限储备估计，避免把一次爆发当成持续输出。
	var bomb := plant.get_node_or_null(^"BombComponent")
	if bomb is BombComponentBase and bomb.is_enabling and not bomb.is_bomb:
		return minf(2.0, float(bomb.bomb_value) / REFERENCE_ZOMBIE_HP)
	match plant.plant_type:
		CharacterRegistry.PlantType.P007Chomper, CharacterRegistry.PlantType.P018Squash:
			return 1.0
		CharacterRegistry.PlantType.P022Caltrop:
			return 0.6
		CharacterRegistry.PlantType.P047SpikeRock:
			return 1.2
	return 0.0


func _bullet_damage(bullet_type: BulletRegistry.BulletType) -> float:
	if bullet_damage_cache.has(bullet_type):
		return bullet_damage_cache[bullet_type]
	var damage := 0.0
	var scene: PackedScene = Global.bullet_registry.get_bullet_scenes(bullet_type)
	if scene != null:
		var projectile: Node = scene.instantiate()
		if projectile is Bullet000NormBase:
			damage = float(projectile.attack_value)
		projectile.free()
	bullet_damage_cache[bullet_type] = damage
	return damage


## 以满血普通僵尸为 1，计入剩余生命、速度和接近房屋的压力。
func _zombie_threat(zombie: Zombie000Base, lane: int) -> float:
	var hp := float(zombie.hp_component.get_all_hp())
	var speed_factor := clampf(zombie.move_component.curr_speed / REFERENCE_ZOMBIE_SPEED, 0.75, 1.5)
	var eat_factor := 1.0
	if zombie.attack_component is AttackComponentZombieNorm:
		eat_factor = clampf(float(zombie.attack_component.curr_attack_value_per_min) / REFERENCE_EAT_RATE, 0.75, 1.5)
	var bounds: Vector2 = lane_bounds[lane]
	var proximity := clampf((bounds.y - zombie.global_position.x) / maxf(1.0, bounds.y - bounds.x), 0.0, 1.0)
	return hp / REFERENCE_ZOMBIE_HP * speed_factor * eat_factor * (1.0 + 0.5 * proximity)


func _create_hud() -> void:
	layer = CanvasLayer.new()
	layer.layer = 110
	layer.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(layer)
	var panel := PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.grow_horizontal = Control.GROW_DIRECTION_END
	panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.13, 0.10, 0.88)
	style.set_corner_radius_all(7)
	style.content_margin_left = 10
	style.content_margin_right = 10
	style.content_margin_top = 6
	style.content_margin_bottom = 6
	panel.add_theme_stylebox_override("panel", style)
	layer.add_child(panel)
	hud = Label.new()
	hud.mouse_filter = Control.MOUSE_FILTER_IGNORE
	hud.add_theme_font_override("font", UI_FONT)
	hud.add_theme_font_size_override("font_size", 15)
	panel.add_child(hud)
	panel.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_LEFT, Control.PRESET_MODE_MINSIZE, 12)
	_update_hud()


func _update_hud() -> void:
	if not is_instance_valid(hud):
		return
	var balanced_count := 0
	var lane_text := PackedStringArray()
	for lane in valid_lanes:
		var balanced: bool = lane_balanced.get(lane, false)
		if balanced:
			balanced_count += 1
		lane_text.append("%d%s %.1f/%.1f" % [
			lane + 1, "✓" if balanced else "·",
			lane_defense.get(lane, 0.0), lane_threat.get(lane, 0.0)
		])
	var status := "%d/%d 路" % [balanced_count, valid_lanes.size()]
	hud.text = "均衡 %.1f / %.1f 秒  ·  %s\n防守/威胁  %s" % [
		accumulated_seconds, REQUIRED_SECONDS, status, "  ".join(lane_text)
	]


func _finish(won: bool) -> void:
	if finished:
		return
	finished = true
	game.main_game_progress = MainGameManager.E_MainGameProgress.GAME_OVER
	TreePauseManager.start_tree_pause(TreePauseManager.E_PauseFactor.GameOver)
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.62)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	layer.add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.add_child(center)
	var panel := PanelContainer.new()
	center.add_child(panel)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 12)
	panel.add_child(box)
	var title := Label.new()
	title.text = "纳什均衡达成" if won else "未达成均衡"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_override("font", UI_FONT)
	title.add_theme_font_size_override("font_size", 27)
	box.add_child(title)
	var detail := Label.new()
	detail.text = "全路均衡累计 %.1f / %.0f 秒" % [accumulated_seconds, REQUIRED_SECONDS]
	detail.add_theme_font_override("font", UI_FONT)
	box.add_child(detail)
	_add_button(box, "继续" if won else "重新开始", _continue_win if won else _restart)
	_add_button(box, "返回主菜单", _return_menu)


func _add_button(box: VBoxContainer, caption: String, action: Callable) -> void:
	var button := Button.new()
	button.text = caption
	button.add_theme_font_override("font", UI_FONT)
	button.pressed.connect(action)
	box.add_child(button)


func _continue_win() -> void:
	game.win_main_game()


func _restart() -> void:
	game.re_main_game()
	TreePauseManager.end_tree_pause_clear_all_pause_factors()
	Global.time_scale = 1.0
	Engine.time_scale = 1.0
	get_tree().reload_current_scene()


func _return_menu() -> void:
	if game.game_para.game_round != 1:
		game.re_main_game()
	TreePauseManager.end_tree_pause_clear_all_pause_factors()
	Global.time_scale = 1.0
	Engine.time_scale = 1.0
	get_tree().change_scene_to_file(Global.main_scene_registry.MainScenesMap[MainSceneRegistry.MainScenes.StartMenu])
