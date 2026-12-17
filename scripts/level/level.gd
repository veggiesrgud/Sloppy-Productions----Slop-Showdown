extends Node3D
const MAX_CHAT_MESSAGE_LENGTH := 160
const MIN_NICKNAME_HEIGHT := 2.0
const MAX_NICKNAME_HEIGHT := 8.0

@export var player_scene: PackedScene

var chat_visible := false
var inventory_visible := false
var player_list_visible := false

var _player_nickname_heights: Dictionary = {}
var _nickname_heights_requested := false
var _nickname_height_requesters: Dictionary = {}
var _last_local_health := 100
var _join_deadline_msec := 0

enum RoundState { WAITING, PLAYING, ENDED }
const ROUND_COUNTDOWN := 5.0
const ROUND_LENGTH := 180.0
var _round_state := RoundState.WAITING
var _round_time_left := ROUND_COUNTDOWN
var _last_synced_second := -1
var _last_synced_state := -1
var _winner_name := ""
var _winner_kills := 0
var _quick_play_session := false

@onready var players_container: Node3D = $PlayersContainer
@onready var main_menu: MainMenuUI = $MainMenuUI
@onready var multiplayer_chat: MultiplayerChatUI = $MultiplayerChatUI
@onready var inventory_ui: InventoryUI = $InventoryUI
@onready var hotbar_ui: HotbarUI = $HotbarUI
@onready var player_list_ui: PlayerListUI = $PlayerListUI
@onready var pause_menu: PauseMenuUI = $PauseMenuUI


func _ready():
	after_ready()
	var gd_chat := get_node_or_null("/root/GDSync")
	if gd_chat:
		gd_chat.expose_func(Callable(self, "show_chat_message"))
		if not gd_chat.client_joined.is_connected(_on_gdsync_client_joined):
			gd_chat.client_joined.connect(_on_gdsync_client_joined)
		if not gd_chat.client_left.is_connected(_on_gdsync_client_left):
			gd_chat.client_left.connect(_on_gdsync_client_left)

	if DisplayServer.get_name() == "headless":
		Network.start_host("", "")

	pause_menu.hide_menu()
	main_menu.show_menu()
	_set_hud_visible(false)
	multiplayer_chat.set_process_input(true)

	if main_menu:
		main_menu.host_pressed.connect(_on_host_pressed)
		main_menu.back_pressed.connect(_on_back_to_game_modes_pressed)
		if main_menu.has_signal("quick_play_matched") and not main_menu.quick_play_matched.is_connected(_on_quick_play_matched):
			main_menu.quick_play_matched.connect(_on_quick_play_matched)
	main_menu.join_pressed.connect(_on_join_pressed)
	main_menu.join_by_code_pressed.connect(_on_join_by_code_pressed)
	main_menu.quit_pressed.connect(_on_quit_pressed)
	main_menu.refresh_servers_pressed.connect(_on_refresh_servers_pressed)
	main_menu.add_server_pressed.connect(_on_add_server_pressed)
	main_menu.remove_server_pressed.connect(_on_remove_server_pressed)
	pause_menu.resume_pressed.connect(_on_pause_resume_pressed)
	pause_menu.main_menu_pressed.connect(_on_pause_main_menu_pressed)
	pause_menu.quit_pressed.connect(_on_pause_quit_pressed)

	if inventory_ui:
		inventory_ui.inventory_closed.connect(_on_inventory_closed)

	if multiplayer_chat:
		multiplayer_chat.message_sent.connect(_on_chat_message_sent)

	Network.server_disconnected.connect(_on_server_disconnected)
	Network.connection_failed.connect(_on_connection_failed)
	Network.connect("player_connected", Callable(self, "_on_player_connected"))
	Network.connect("leaderboard_changed", Callable(self, "_refresh_player_list"))
	Network.connect("lan_servers_changed", Callable(self, "_on_lan_servers_changed"))
	Network.connect("lobby_game_created", Callable(self, "_on_lobby_game_created"))
	Network.connect("lobby_game_joined", Callable(self, "_on_lobby_game_joined"))
	Network.connect("lobby_peer_connected", Callable(self, "_on_lobby_peer_connected"))
	Network.connect("lobby_peer_disconnected", Callable(self, "_on_lobby_peer_disconnected"))
	Network.connect("lobby_error", Callable(self, "_on_lobby_error"))
	multiplayer.peer_disconnected.connect(_remove_player)
	Network.start_lan_discovery()
	_refresh_server_list()
	_update_mouse_mode()


func _process(_delta: float) -> void:
	if _join_deadline_msec > 0 and Time.get_ticks_msec() >= _join_deadline_msec:
		_join_deadline_msec = 0
		if _get_local_player() == null:
			Network.leave_game()
			main_menu.set_status("Server not available")
	var can_show_player_list := (
		not main_menu.is_menu_visible() and not pause_menu.is_menu_visible() and multiplayer.has_multiplayer_peer()
	)
	if Input.is_key_pressed(KEY_TAB) and can_show_player_list:
		if not player_list_visible:
			_show_player_list()
	elif player_list_visible:
		_hide_player_list()
	_tick_round(_delta)
	_watchdog_local_player()


func _set_hud_visible(show_hud: bool) -> void:
	var hud := get_node_or_null("HUD") as CanvasLayer
	if hud:
		hud.visible = show_hud


func _reset_round() -> void:
	_round_state = RoundState.WAITING
	_round_time_left = ROUND_COUNTDOWN
	_last_synced_second = -1
	_last_synced_state = -1
	_winner_name = ""
	_winner_kills = 0
	_update_round_ui(RoundState.WAITING, ROUND_COUNTDOWN, "", 0)


func _watchdog_local_player() -> void:
	if DisplayServer.get_name() == "headless":
		return
	if not multiplayer.has_multiplayer_peer():
		return
	if main_menu.is_menu_visible() or pause_menu.is_menu_visible():
		return
	var local := _get_local_player()
	if local == null:
		var me := multiplayer.get_unique_id()
		if me <= 0:
			return
		push_warning("Local player missing after join, respawning id " + str(me))
		_add_player(me, Network.players.get(me, {}))
		return
	if get_viewport().get_camera_3d() == null:
		var player_cam := local.get_node_or_null("SpringArmOffset/SpringArm3D/Camera3D") as Camera3D
		if player_cam:
			push_warning("No current camera, forcing local player camera")
			player_cam.current = true


func after_ready():
	var ip_address: String = Network.SERVER_ADDRESS
	if OS.has_feature("windows"):
		if OS.has_environment("COMPUTERNAME"):
			var resolved := IP.resolve_hostname(str(OS.get_environment("COMPUTERNAME")), IP.TYPE_IPV4)
			if not resolved.is_empty():
				ip_address = resolved
	elif OS.has_feature("x11"):
		if OS.has_environment("HOSTNAME"):
			var resolved := IP.resolve_hostname(str(OS.get_environment("HOSTNAME")), IP.TYPE_IPV4)
			if not resolved.is_empty():
				ip_address = resolved
	elif OS.has_feature("OSX"):
		if OS.has_environment("HOSTNAME"):
			var resolved := IP.resolve_hostname(str(OS.get_environment("HOSTNAME")), IP.TYPE_IPV4)
			if not resolved.is_empty():
				ip_address = resolved


func _on_server_disconnected():
	_reset_session_ui()
func _on_connection_failed() -> void:
	_join_deadline_msec = 0
	main_menu.set_status("Server not available")


func _reset_session_ui() -> void:
	for child in players_container.get_children():
		child.queue_free()

	var loot_root := get_node_or_null("Environment/ItemContainer")
	if loot_root:
		for child in loot_root.get_children():
			child.queue_free()

	chat_visible = false
	inventory_visible = false
	_hide_player_list()
	_player_nickname_heights.clear()
	_nickname_heights_requested = false
	_nickname_height_requesters.clear()
	multiplayer_chat.close_chat()
	multiplayer_chat.clear_chat()
	if inventory_ui:
		inventory_ui.close_inventory()
		inventory_ui.current_player = null
	if hotbar_ui:
		hotbar_ui.set_player(null)
	_hide_pause_menu(false)
	main_menu.set_status("")
	main_menu.show_menu()
	_set_hud_visible(false)
	_reset_round()
	Network.start_lan_discovery()
	_refresh_server_list()
	_last_local_health = 100
	_update_health_hud(100)
	_update_mouse_mode()


func _on_player_connected(peer_id, player_info):
	var player = _add_player(peer_id, player_info)
	if peer_id == multiplayer.get_unique_id() and player:
		_join_deadline_msec = 0
		main_menu.set_status("")
		main_menu.hide_menu()
		_set_hud_visible(true)
		_update_mouse_mode()
	if multiplayer.is_server() and player:
		player.call_deferred("_sync_inventory_to_owner")
	if multiplayer.is_server():
		if peer_id != 1:
			call_deferred("_sync_nickname_heights_to_peer", peer_id)
	elif not _nickname_heights_requested:
		_nickname_heights_requested = true
		call_deferred("_request_nickname_heights")
	if multiplayer.is_server():
		_last_synced_state = -1
		_last_synced_second = -1
	_refresh_player_list()


func _on_gdsync_client_joined(_client_id: int) -> void:
	if not _quick_play_session:
		return
	_spawn_online_players()

func _on_gdsync_client_left(client_id: int) -> void:
	if not _quick_play_session:
		return
	var node_name := str(client_id)
	if players_container.has_node(node_name):
		players_container.get_node(node_name).queue_free()

func _on_quick_play_matched() -> void:
	_quick_play_session = true
	_join_deadline_msec = 0
	main_menu.set_status("")
	main_menu.hide_menu()
	_set_hud_visible(true)
	_spawn_online_players()
	_update_mouse_mode()

func _leave_online_session() -> void:
	if not _quick_play_session:
		return
	_quick_play_session = false
	var gd := get_node_or_null("/root/GDSync")
	if gd:
		gd.lobby_leave()

func _spawn_online_players() -> void:
	var gd := get_node_or_null("/root/GDSync")
	if gd == null:
		return
	var clients: Array = gd.lobby_get_all_clients()
	var my_id := int(gd.get_client_id())
	if not clients.has(my_id):
		clients.append(my_id)
	clients.sort()
	var slot_index := 0
	for cid in clients:
		_add_online_player(int(cid), slot_index)
		slot_index += 1
	var local := _get_local_player()
	if local:
		if not local.health_updated.is_connected(_on_local_health_updated):
			local.health_updated.connect(_on_local_health_updated)
		_last_local_health = local.health
		call_deferred("_update_health_hud", local.health)
	call_deferred("update_local_inventory_display")

const ONLINE_SPAWN_SLOTS: Array[Vector3] = [
	Vector3(-10, 1.0, -8),
	Vector3(10, 1.0, 8),
	Vector3(10, 1.0, -8),
	Vector3(-10, 1.0, 8),
	Vector3(0, 1.0, -12),
	Vector3(0, 1.0, 12),
]

func _add_online_player(client_id: int, slot_index: int = 0) -> Character:
	if players_container.has_node(str(client_id)):
		return players_container.get_node(str(client_id)) as Character
	var gd := get_node_or_null("/root/GDSync")
	var player = player_scene.instantiate()
	player.name = str(client_id)
	player.set("gdsync_online", true)
	player.set("gdsync_client_id", client_id)
	var spawn := ONLINE_SPAWN_SLOTS[slot_index % ONLINE_SPAWN_SLOTS.size()]
	player.position = spawn
	players_container.add_child(player, true)
	player.set("_spawn_point", player.global_position)

	var nick := "Player_" + str(client_id)
	var skin_name := "blue"
	if gd:
		nick = str(gd.player_get_data(client_id, "nick", nick))
		skin_name = str(gd.player_get_data(client_id, "skin", skin_name))
	nick = Network.sanitize_nickname(nick, "Player_" + str(client_id))
	player.nickname.text = nick
	var skin_enum = Network.sanitize_skin_value(skin_name)
	player.set_player_skin(skin_enum)

	var sync := PropertySynchronizer.new()
	sync.name = "GDSyncSync"
	sync.node_path = ".."
	sync.properties = PackedStringArray(["position"])
	sync.broadcast = PropertySynchronizer.BROADCAST_MODE.WHEN_OWNER
	sync.process = PropertySynchronizer.PROCESS_MODE.PHYSICS_PROCESS
	sync.refresh_rate = 30
	sync.interpolated = true
	sync.interpolation_speed = 35.0
	player.add_child(sync)
	if gd:
		gd.set_gdsync_owner(sync, client_id)

	var rot_sync := PropertySynchronizer.new()
	rot_sync.name = "GDSyncRotSync"
	rot_sync.node_path = "../GodotRobot3D"
	rot_sync.properties = PackedStringArray(["rotation"])
	rot_sync.broadcast = PropertySynchronizer.BROADCAST_MODE.WHEN_OWNER
	rot_sync.process = PropertySynchronizer.PROCESS_MODE.PHYSICS_PROCESS
	rot_sync.refresh_rate = 30
	rot_sync.interpolated = true
	rot_sync.interpolation_speed = 35.0
	player.add_child(rot_sync)
	if gd:
		gd.set_gdsync_owner(rot_sync, client_id)
	return player

func _on_host_pressed(nickname: String, skin: String, is_public: bool = true, custom_code: String = ""):
	var error = Network.start_host(nickname, skin, is_public, custom_code)
	if error:
		push_warning("Failed to host game. Error: " + str(error))
		main_menu.show_menu()
		_update_mouse_mode()
		return
	Network.stop_lan_discovery()
	var lan_ip := Network.get_local_ip()
	var code := Network.ip_to_code(lan_ip)
	_show_join_code_popup(code, lan_ip, is_public)


func _on_join_pressed(nickname: String, skin: String, address: String):
	var typed = address.strip_edges()
	if typed.is_empty():
		main_menu.set_status("Enter a code")
		return
	var decoded = Network.code_to_ip(typed)
	var target_ip = typed
	if not decoded.is_empty():
		target_ip = decoded
	elif not typed.contains("."):
		var host := Network.find_lan_host_by_code(typed)
		if host.is_empty():
			main_menu.set_status("Invalid code - use the code from the host's popup")
			return
		target_ip = str(host.get("address", typed))
	var error = Network.join_game(nickname, skin, target_ip)
	if error:
		push_warning("Failed to join game. Error: " + str(error))
		main_menu.set_status("Server not available")
		main_menu.show_menu()
		_update_mouse_mode()
		return
	Network.stop_lan_discovery()
	main_menu.set_status("Connecting...")
	_join_deadline_msec = Time.get_ticks_msec() + 8000


func _on_join_by_code_pressed(nickname: String, skin: String, join_code: String):
	Network.join_by_code(join_code, nickname, skin)
	main_menu.set_status("Joining via lobby...")
	_join_deadline_msec = Time.get_ticks_msec() + 15000


func _on_refresh_servers_pressed() -> void:
	Network.refresh_lan_discovery()
	_refresh_server_list()


func _on_add_server_pressed(address: String) -> void:
	Network.save_server(address, address)
	_refresh_server_list()


func _on_remove_server_pressed(address: String) -> void:
	if address.is_empty():
		return
	Network.remove_server(address)
	_refresh_server_list()


func _on_lan_servers_changed(_servers: Array) -> void:
	_refresh_server_list()


func _on_lobby_game_created(game_id: String, join_code: String, is_public: bool) -> void:
	_show_join_code_popup(join_code, "", is_public)
	_join_deadline_msec = 0

func _show_join_code_popup(join_code: String, host_ip: String = "", is_public: bool = true) -> void:
	var dialog = ConfirmationDialog.new()
	dialog.title = "Game Hosted!"
	var mode_text = "Public (listed in server browser)" if is_public else "Private (code only)"
	var ip_text = ""
	if not host_ip.is_empty() and host_ip != "127.0.0.1":
		ip_text = "\n\nHost IP: %s" % host_ip
	var label = RichTextLabel.new()
	label.bbcode_enabled = true
	label.fit_content = true
	label.scroll_active = false
	label.text = "Share this code with friends:\n\n[center][b][font_size=32]%s[/font_size][/b][/center]\n\n%s%s" % [join_code, mode_text, ip_text]
	dialog.add_child(label)
	var copy_btn = Button.new()
	copy_btn.text = "Copy to Clipboard"
	copy_btn.pressed.connect(func(): DisplayServer.clipboard_set(join_code))
	dialog.add_child(copy_btn)
	dialog.get_ok_button().text = "Close"
	dialog.popup_centered()
	add_child(dialog)


func _on_lobby_game_joined(game_id: String, join_code: String, peer_id: int, host_address: String, host_port: int, is_public: bool, max_players: int) -> void:
	main_menu.set_status("Connected! Waiting for host...")
	_join_deadline_msec = 0


func _on_lobby_peer_connected(peer_id: int) -> void:
	print("lobby peer connected: %d" % peer_id)


func _on_lobby_peer_disconnected(peer_id: int) -> void:
	print("lobby peer disconnected: %d" % peer_id)


func _on_lobby_error(message: String) -> void:
	push_warning("Lobby error: %s" % message)
	main_menu.set_status("Error: %s" % message)
	main_menu.show_menu()
	_update_mouse_mode()


func _refresh_server_list() -> void:
	if main_menu and main_menu.has_method("set_server_list"):
		main_menu.set_server_list(Network.get_server_list())


func _on_local_health_updated(health) -> void:
	_update_health_hud(health)


func _update_health_hud(health) -> void:
	var label := get_node_or_null("HUD/Health") as Label
	if label:
		label.text = str(maxi(int(health), 0)) + "%"
	if int(health) >= _last_local_health:
		_last_local_health = int(health)
		return
	_last_local_health = int(health)
	var flash := get_node_or_null("HUD/HitFlash") as ColorRect
	if flash:
		flash.modulate.a = 0.45
		var tween := create_tween()
		tween.tween_property(flash, "modulate:a", 0.0, 0.35)


func _add_player(id: int, player_info: Dictionary) -> Character:
	if DisplayServer.get_name() == "headless" and id == 1:
		return null

	if players_container.has_node(str(id)):
		return players_container.get_node(str(id)) as Character

	var player = player_scene.instantiate()
	player.name = str(id)
	player.position = get_spawn_point(id)
	players_container.add_child(player, true)
	player.set("_spawn_point", player.global_position)

	var nick = Network.sanitize_nickname(str(player_info.get("nick", "")), "Player_" + str(id))
	player.nickname.text = nick

	var skin_enum = Network.sanitize_skin_value(player_info.get("skin", Character.SkinColor.BLUE))
	player.set_player_skin(skin_enum)
	if id == multiplayer.get_unique_id():
		if not player.health_updated.is_connected(_on_local_health_updated):
			player.health_updated.connect(_on_local_health_updated)
		_last_local_health = player.health
		call_deferred("_update_health_hud", player.health)
	_apply_player_nickname_height(id)
	return player


func get_spawn_point(id: int) -> Vector3:
	var spawn_angle := fmod(float(id) * 2.399963229728653, 2.0 * PI)
	var spawn_point := Vector2.from_angle(spawn_angle) * 10
	return Vector3(spawn_point.x, 1.0, spawn_point.y)


func _remove_player(id):
	_player_nickname_heights.erase(id)
	if not players_container.has_node(str(id)):
		call_deferred("_refresh_player_list")
		return
	var player_node = players_container.get_node(str(id))
	if player_node:
		player_node.queue_free()
	call_deferred("_refresh_player_list")


func _on_quit_pressed() -> void:
	_leave_online_session()
	Network.leave_game()
	get_tree().quit()

func _on_back_to_game_modes_pressed() -> void:
	_leave_online_session()
	Network.leave_game()
	get_tree().change_scene_to_file("res://scenes/modes.tscn")


func toggle_chat():
	if main_menu.is_menu_visible() or is_gameplay_input_blocked():
		return

	multiplayer_chat.toggle_chat()
	chat_visible = multiplayer_chat.is_chat_visible()
	_update_mouse_mode()


func is_chat_visible() -> bool:
	return multiplayer_chat.is_chat_visible()


func _input(event):
	if event.is_action_pressed("pause"):
		_handle_pause_action()
		get_viewport().set_input_as_handled()
		return

	if is_gameplay_input_blocked():
		return

	if event.is_action_pressed("toggle_chat"):
		toggle_chat()
	elif chat_visible and multiplayer_chat.message.has_focus():
		pass
	elif event.is_action_pressed("inventory"):
		toggle_inventory()
	elif event is InputEventKey and event.pressed and event.keycode == KEY_F1:
		_debug_add_item()
	elif event is InputEventKey and event.pressed and event.keycode == KEY_F2:
		_debug_print_inventory()


func _on_chat_message_sent(message_text: String) -> void:
	chat_visible = multiplayer_chat.is_chat_visible()
	_update_mouse_mode()

	var trimmed_message = _sanitize_chat_message(message_text)
	if trimmed_message.is_empty():
		return

	if _quick_play_session:
		var gd := get_node_or_null("/root/GDSync")
		if gd:
			var nick := str(gd.player_get_data(gd.get_client_id(), "nick", "Player"))
			gd.call_func_all(Callable(self, "show_chat_message"), nick, trimmed_message)
		return
	if multiplayer.is_server():
		_broadcast_chat_message(multiplayer.get_unique_id(), trimmed_message)
	else:
		submit_chat_message.rpc_id(1, trimmed_message)


@rpc("any_peer", "reliable")
func submit_chat_message(message_text: String):
	if not multiplayer.is_server():
		return
	var sender_id = multiplayer.get_remote_sender_id()
	var trimmed_message = _sanitize_chat_message(message_text)
	if trimmed_message.is_empty():
		return
	_broadcast_chat_message(sender_id, trimmed_message)


func _broadcast_chat_message(sender_id: int, message_text: String):
	var player_info = Network.players.get(sender_id, {})
	var nick = Network.sanitize_nickname(str(player_info.get("nick", "")), "Player_" + str(sender_id))
	show_chat_message.rpc(nick, message_text)


@rpc("any_peer", "call_local", "reliable")
func show_chat_message(nick: String, msg: String):
	multiplayer_chat.add_message(nick, msg)


func _sanitize_chat_message(message_text: String) -> String:
	var clean = message_text.strip_edges()
	if clean.length() > MAX_CHAT_MESSAGE_LENGTH:
		clean = clean.substr(0, MAX_CHAT_MESSAGE_LENGTH)
	return clean


func toggle_inventory():
	if main_menu.is_menu_visible() or is_gameplay_input_blocked():
		return

	var local_player = _get_local_player()
	if not local_player:
		return

	inventory_visible = !inventory_visible
	if inventory_visible:
		inventory_ui.open_inventory(local_player)
	else:
		inventory_ui.close_inventory()
	_update_mouse_mode()


func is_inventory_visible() -> bool:
	return inventory_visible


func _show_player_list() -> void:
	if main_menu.is_menu_visible() or pause_menu.is_menu_visible() or not multiplayer.has_multiplayer_peer():
		return
	player_list_visible = true
	player_list_ui.show_players(Network.players, multiplayer.get_unique_id())


func _hide_player_list() -> void:
	player_list_visible = false
	if player_list_ui:
		player_list_ui.hide_players()


func _refresh_player_list() -> void:
	if player_list_visible and player_list_ui:
		player_list_ui.refresh_players(Network.players, multiplayer.get_unique_id())


func register_player_nickname_height(player_id: int, height: float) -> void:
	if not multiplayer.is_server() or player_id <= 0:
		return
	var normalized_height := _normalize_nickname_height(height)
	_store_and_apply_player_nickname_height(player_id, normalized_height)
	sync_player_nickname_height.rpc(player_id, normalized_height)


@rpc("any_peer", "reliable")
func sync_player_nickname_height(player_id: int, height: float) -> void:
	if multiplayer.get_remote_sender_id() != 1:
		return
	_store_and_apply_player_nickname_height(player_id, _normalize_nickname_height(height))


func _request_nickname_heights() -> void:
	if multiplayer.is_server() or not multiplayer.has_multiplayer_peer():
		return
	request_nickname_heights.rpc_id(1)


@rpc("any_peer", "reliable")
func request_nickname_heights() -> void:
	if not multiplayer.is_server():
		return
	var requester_id := multiplayer.get_remote_sender_id()
	if requester_id <= 0 or _nickname_height_requesters.has(requester_id):
		return
	_nickname_height_requesters[requester_id] = true
	_sync_nickname_heights_to_peer(requester_id)


func _sync_nickname_heights_to_peer(peer_id: int) -> void:
	if not multiplayer.is_server() or peer_id <= 0:
		return
	for child in players_container.get_children():
		var player := child as Character
		if not player:
			continue
		var player_id := str(player.name).to_int()
		var height := float(_player_nickname_heights.get(player_id, player.get_current_nickname_height()))
		sync_player_nickname_height.rpc_id(peer_id, player_id, _normalize_nickname_height(height))


func _store_and_apply_player_nickname_height(player_id: int, height: float) -> void:
	if player_id <= 0:
		return
	_player_nickname_heights[player_id] = height
	_apply_player_nickname_height(player_id)


func _apply_player_nickname_height(player_id: int) -> void:
	if not _player_nickname_heights.has(player_id):
		return
	var player := players_container.get_node_or_null(str(player_id)) as Character
	if player:
		player.apply_synced_nickname_height(float(_player_nickname_heights[player_id]))


func _normalize_nickname_height(height: float) -> float:
	if is_nan(height) or is_inf(height):
		return MIN_NICKNAME_HEIGHT
	return clampf(height, MIN_NICKNAME_HEIGHT, MAX_NICKNAME_HEIGHT)


func _on_inventory_closed():
	inventory_visible = false
	_update_mouse_mode()


func _tick_round(delta: float) -> void:
	if not multiplayer.has_multiplayer_peer() or not multiplayer.is_server():
		return
	if _round_state == RoundState.WAITING:
		if not _all_players_spawned():
			_round_time_left = ROUND_COUNTDOWN
			_sync_round_if_needed()
			return
		_round_time_left -= delta
		if _round_time_left <= 0.0:
			_round_state = RoundState.PLAYING
			_round_time_left = ROUND_LENGTH
	elif _round_state == RoundState.PLAYING:
		_round_time_left -= delta
		if _round_time_left <= 0.0:
			_round_state = RoundState.ENDED
			_round_time_left = 0.0
			_pick_winner()
	_sync_round_if_needed()


func _sync_round_if_needed() -> void:
	var sec := int(ceil(_round_time_left))
	if sec == _last_synced_second and _round_state == _last_synced_state:
		return
	_last_synced_second = sec
	_last_synced_state = _round_state
	_sync_round.rpc(_round_state, _round_time_left, _winner_name, _winner_kills)


@rpc("any_peer", "call_local", "reliable")
func _sync_round(state: int, time_left: float, winner_name: String, winner_kills: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 1 and not (sender == 0 and multiplayer.is_server()):
		return
	_update_round_ui(state, time_left, winner_name, winner_kills)


func _all_players_spawned() -> bool:
	for id in Network.players:
		if int(id) == 1:
			continue
		if not players_container.has_node(str(id)):
			return false
	return true


func _pick_winner() -> void:
	_winner_name = ""
	_winner_kills = -1
	for id in Network.players:
		var info: Dictionary = Network.players[id]
		var k := int(info.get("kills", 0))
		if k > _winner_kills:
			_winner_kills = k
			_winner_name = str(info.get("nick", "Player_" + str(id)))
	if _winner_kills < 0:
		_winner_kills = 0
	if _winner_name.is_empty():
		_winner_name = "Nobody"


func _update_round_ui(state: int, time_left: float, winner_name: String, winner_kills: int) -> void:
	_round_state = state
	_round_time_left = time_left
	_winner_name = winner_name
	_winner_kills = winner_kills
	var timer_label := get_node_or_null("HUD/RoundTimer") as Label
	var banner := get_node_or_null("HUD/WinBanner") as Label
	if timer_label:
		match state:
			RoundState.WAITING:
				timer_label.visible = true
				timer_label.text = "ROUND STARTS IN %d" % maxi(1, int(ceil(time_left)))
			RoundState.PLAYING:
				timer_label.visible = true
				timer_label.text = "%d:%02d" % [int(time_left) / 60, int(time_left) % 60]
			_:
				timer_label.visible = false
	if banner:
		if state == RoundState.ENDED:
			banner.visible = true
			banner.text = "SUPER SLOPPY WIN!\n%s" % winner_name
		else:
			banner.visible = false


func is_gameplay_input_blocked() -> bool:
	if pause_menu.is_menu_visible():
		return true
	if multiplayer.has_multiplayer_peer():
		return _round_state != RoundState.PLAYING
	return false


func is_camera_input_blocked() -> bool:
	return is_gameplay_input_blocked() or inventory_visible or multiplayer_chat.is_chat_visible()


func _handle_pause_action() -> void:
	if inventory_visible:
		_close_inventory()
		return
	if multiplayer_chat.is_chat_visible():
		_close_chat()
		return
	if pause_menu.is_menu_visible():
		_hide_pause_menu()
		return
	if main_menu.is_menu_visible() or not multiplayer.has_multiplayer_peer():
		return
	_show_pause_menu()


func _show_pause_menu() -> void:
	pause_menu.show_menu()
	_update_mouse_mode()


func _hide_pause_menu(restore_mouse_mode: bool = true) -> void:
	if not pause_menu.is_menu_visible():
		return
	pause_menu.hide_menu()
	if restore_mouse_mode:
		_update_mouse_mode()


func _close_chat() -> void:
	multiplayer_chat.close_chat()
	chat_visible = false
	_update_mouse_mode()


func _close_inventory() -> void:
	inventory_ui.close_inventory()
	inventory_visible = false
	_update_mouse_mode()


func _update_mouse_mode() -> void:
	if DisplayServer.get_name() == "headless":
		return
	var ui_requires_cursor := (
		main_menu.is_menu_visible()
		or pause_menu.is_menu_visible()
		or inventory_visible
		or (not multiplayer.has_multiplayer_peer() and not _quick_play_session)
	)
	if ui_requires_cursor:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	else:
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _on_pause_resume_pressed() -> void:
	_hide_pause_menu()


func _on_pause_main_menu_pressed() -> void:
	_hide_pause_menu(false)
	_leave_online_session()
	Network.leave_game()
	if not main_menu.is_menu_visible():
		_reset_session_ui()


func _on_pause_quit_pressed() -> void:
	_leave_online_session()
	Network.leave_game()
	get_tree().quit()


func update_local_inventory_display():
	if inventory_ui:
		inventory_ui.refresh_display()
	if hotbar_ui:
		hotbar_ui.set_player(_get_local_player())
		hotbar_ui.refresh()


func _get_local_player() -> Character:
	if _quick_play_session:
		var gd := get_node_or_null("/root/GDSync")
		var cid := -1
		if gd:
			cid = int(gd.get_client_id())
		if cid >= 0 and players_container.has_node(str(cid)):
			return players_container.get_node(str(cid)) as Character
		return null
	var local_player_id = multiplayer.get_unique_id()
	if players_container.has_node(str(local_player_id)):
		return players_container.get_node(str(local_player_id)) as Character
	return null


func _debug_add_item():
	if not OS.is_debug_build() or not multiplayer.is_server():
		return
	var local_player = _get_local_player()
	if local_player:
		var test_items: Array[String] = []
		for item_id in ItemDatabase.get_all_items():
			test_items.append(str(item_id))
		if test_items.is_empty():
			return
		var random_item = test_items[randi() % test_items.size()]
		local_player.request_add_item.rpc_id(1, random_item, 1)


func _debug_print_inventory():
	var local_player = _get_local_player()
	if local_player and local_player.get_inventory():
		var inventory = local_player.get_inventory()
		print("=== Inventory Debug ===")
		for i in range(inventory.slots.size()):
			var slot = inventory.get_slot(i)
			if slot and not slot.is_empty():
				print("Slot ", i, ": ", slot.item_id, " x", slot.quantity)
		print("=====================")
	else:
		print("No inventory found for local player")
