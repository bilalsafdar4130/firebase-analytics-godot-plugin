class_name MSFirestore
extends MSService
## Cloud Firestore for saved player data. Reached as `MobileServices.firestore`.
##
##     var doc := await MobileServices.firestore.get_document("users/" + uid)
##     if doc["ok"] and doc["exists"]: print(doc["data"])
##
##     await MobileServices.firestore.commit([{
##         "path": "users/" + uid,
##         "set": {"displayName": "BOLT", "stats": {"wins": 3}},  # merged, leaf by leaf
##         "transforms": [{"field": "lastLoginAt", "op": "server_time"}],
##     }])
##
## FOR PERSISTENT DATA, NOT REAL-TIME PLAY. Profiles, progress, inventories,
## settings: written at checkpoints by the game, a few times a session. Never
## per frame, never for match state -- that is what the game's netcode is for.
##
## REST, LIKE [MSFirebaseAuth]: no native SDK, so no offline cache either. The
## design this assumes is LOCAL-FIRST: the game's own save is the truth on the
## device and Firestore is where it is backed up and merged. Every request
## needs the network; every failure comes back as a dictionary
## (`NETWORK_ERROR` is the normal offline answer) and the game tries again later.
##
## VALUES. Godot values map to Firestore's: bool, int (64-bit), float, String,
## null, Dictionary (map), Array (array). A Firestore timestamp is read back as
## its RFC 3339 String. Payloads are plain Dictionaries -- nothing to strip.
##
## TRANSACTIONS. [method begin_transaction], [method get_document] with the
## transaction id, then [method commit] with it: Firestore applies the writes
## only if nothing it read changed in between (ABORTED otherwise -- read and
## try again). That is the safe way to update counters such as currency.

var auth: MSFirebaseAuth = null
var http: MSHttp = null


func is_enabled() -> bool:
	return config != null and bool(config.firestore["enabled"])


func is_available() -> bool:
	return auth != null and auth.is_available()


func guard(what: String) -> Dictionary:
	if not is_enabled():
		return MSError.make(
			MSError.SERVICE_DISABLED,
			"cannot %s: firestore is switched off in mobile_services.cfg." % what,
			service_name
		)
	if not is_available():
		return MSError.make(
			MSError.INVALID_CONFIGURATION,
			"cannot %s: Firebase Auth is not configured (see firebase_auth)." % what,
			service_name
		)
	return {}


func setup() -> void:
	if not is_enabled():
		return
	if http == null:
		http = MSHttp.new()
		http.name = "http"
		add_child(http)
	http.timeout_seconds = float(config.firestore["timeout_seconds"])
	_started = is_available()


# --- Requests -----------------------------------------------------------

## Reads one document. `{"ok": true, "exists": bool, "data": Dictionary,
## "update_time": String}`; a missing document is `exists = false`, not an error.
func get_document(path: String, transaction: String = "") -> Dictionary:
	if not transaction.is_empty():
		return await _get_in_transaction(path, transaction)
	var reply := await _request(HTTPClient.METHOD_GET, "/documents/" + _encode_path(path), "")
	if not reply["ok"]:
		if int(reply.get("status", 0)) == 404 and not bool(reply.get("network", false)):
			return {"ok": true, "exists": false, "data": {}, "update_time": ""}
		return _failed(record(translate(reply, service_name)))
	var doc: Dictionary = reply["data"]
	return {
		"ok": true,
		"exists": true,
		"data": decode_fields(doc.get("fields", {})),
		"update_time": str(doc.get("updateTime", "")),
	}


## A read inside a transaction goes through batchGet, which answers a missing
## document as `missing` rather than an error. (A GET with ?transaction= is
## also valid REST, but the Firestore emulator never answers it, and the tests
## run against the emulator.)
func _get_in_transaction(path: String, transaction: String) -> Dictionary:
	var name := "%s/%s" % [document_root(), path.trim_prefix("/")]
	var reply := await _request(
		HTTPClient.METHOD_POST, "/documents:batchGet",
		JSON.stringify({"documents": [name], "transaction": transaction})
	)
	if not reply["ok"]:
		return _failed(record(translate(reply, service_name)))
	return read_batch_get(reply["list"])


## The first result of a batchGet answer, in [method get_document]'s shape.
static func read_batch_get(results: Array) -> Dictionary:
	for item in results:
		if not (item is Dictionary):
			continue
		if item.has("found"):
			var doc: Dictionary = item["found"]
			return {
				"ok": true, "exists": true,
				"data": decode_fields(doc.get("fields", {})),
				"update_time": str(doc.get("updateTime", "")),
			}
		if item.has("missing"):
			return {"ok": true, "exists": false, "data": {}, "update_time": ""}
	return _failed(MSError.make(MSError.UNKNOWN, "batchGet answered with no document", "firestore"))


## Applies writes atomically: all of them, or none. See [method write_to_rest]
## for the write format. `{"ok": true, "transform_results": [[...], ...]}` with
## one array per write holding its transforms' resulting values.
func commit(writes: Array, transaction: String = "") -> Dictionary:
	var body := {"writes": []}
	for write in writes:
		body["writes"].append(write_to_rest(write, document_root()))
	if not transaction.is_empty():
		body["transaction"] = transaction
	var reply := await _request(HTTPClient.METHOD_POST, "/documents:commit", JSON.stringify(body))
	if not reply["ok"]:
		return _failed(record(translate(reply, service_name)))
	var results: Array = []
	for result in reply["data"].get("writeResults", []):
		var values: Array = []
		for value in (result.get("transformResults", []) if result is Dictionary else []):
			values.append(decode_value(value))
		results.append(values)
	return {"ok": true, "transform_results": results, "commit_time": str(reply["data"].get("commitTime", ""))}


func delete_document(path: String) -> Dictionary:
	return await commit([{"path": path, "delete": true}])


## Starts a read-write transaction. `{"ok": true, "transaction": id}`.
func begin_transaction() -> Dictionary:
	var reply := await _request(
		HTTPClient.METHOD_POST, "/documents:beginTransaction",
		JSON.stringify({"options": {"readWrite": {}}})
	)
	if not reply["ok"]:
		return _failed(record(translate(reply, service_name)))
	return {"ok": true, "transaction": str(reply["data"].get("transaction", ""))}


## Gives a transaction up (optional: an abandoned one expires on its own).
func rollback(transaction: String) -> void:
	if transaction.is_empty():
		return
	await _request(HTTPClient.METHOD_POST, "/documents:rollback", JSON.stringify({"transaction": transaction}))


func _request(method: int, path: String, body: String) -> Dictionary:
	var problem := guard("reach Firestore")
	if not problem.is_empty():
		return _failed(problem)
	var reply := {}
	# One retry with a forced token refresh: an ID token can expire between the
	# check and the request, which Firestore answers UNAUTHENTICATED.
	for attempt in 2:
		var token := await auth.get_id_token(attempt > 0)
		if not token["ok"]:
			return token
		reply = await http.send(method, _base() + path, PackedStringArray([
			"Content-Type: application/json",
			"Authorization: Bearer " + str(token["token"]),
		]), body)
		if int(reply.get("status", 0)) != 401:
			break
	return reply


func _base() -> String:
	var emulator := str(config.firestore["emulator_host"]).strip_edges()
	var host := ("http://" + emulator) if not emulator.is_empty() else "https://firestore.googleapis.com"
	return "%s/v1/projects/%s/databases/%s" % [host, auth.project.project_id, str(config.firestore["database"])]


## `projects/<id>/databases/<db>/documents`, the prefix of every document name.
func document_root() -> String:
	return "projects/%s/databases/%s/documents" % [auth.project.project_id, str(config.firestore["database"])]


static func _encode_path(path: String) -> String:
	var parts := PackedStringArray()
	for part in path.split("/", false):
		parts.append(part.uri_encode())
	return "/".join(parts)


static func _failed(error: Dictionary) -> Dictionary:
	var copy := error.duplicate()
	copy["ok"] = false
	return copy


# --- The pure half: Godot values <-> Firestore REST JSON ------------------

## One game-side write as a REST `Write`. Keys:
## - `path`: "collection/doc[/collection/doc...]"
## - `delete`: true to delete the document (nothing else is read)
## - `set`: fields to write. MERGED: only the leaf fields given are touched,
##   unless `mask` says otherwise.
## - `mask`: explicit field paths to replace (a map listed here is replaced
##   whole, keys missing from `set` are removed). Default: every leaf of `set`.
## - `transforms`: [{field, op, value}], op one of server_time, increment,
##   maximum, minimum, union (appendMissingElements), remove (removeAllFromArray).
## - `exists`: true / false, a precondition on the document existing.
static func write_to_rest(write: Dictionary, root: String) -> Dictionary:
	var name := "%s/%s" % [root, str(write["path"]).trim_prefix("/")]
	var rest := {}
	if bool(write.get("delete", false)):
		rest["delete"] = name
	else:
		var fields: Dictionary = write.get("set", {})
		rest["update"] = {"name": name, "fields": encode_fields(fields)}
		var mask: Array = write.get("mask", leaf_paths(fields))
		var quoted: Array = []
		for path in mask:
			quoted.append(quote_path(str(path)))
		rest["updateMask"] = {"fieldPaths": quoted}
		var transforms: Array = []
		for t in write.get("transforms", []):
			transforms.append(transform_to_rest(t))
		if not transforms.is_empty():
			rest["updateTransforms"] = transforms
	if write.has("exists"):
		rest["currentDocument"] = {"exists": bool(write["exists"])}
	return rest


static func transform_to_rest(t: Dictionary) -> Dictionary:
	var rest := {"fieldPath": quote_path(str(t["field"]))}
	match str(t.get("op", "")):
		"server_time":
			rest["setToServerValue"] = "REQUEST_TIME"
		"increment":
			rest["increment"] = encode_value(t["value"])
		"maximum":
			rest["maximum"] = encode_value(t["value"])
		"minimum":
			rest["minimum"] = encode_value(t["value"])
		"union":
			rest["appendMissingElements"] = encode_value(Array(t["value"]))["arrayValue"]
		"remove":
			rest["removeAllFromArray"] = encode_value(Array(t["value"]))["arrayValue"]
		_:
			push_error("[MobileServices/firestore] unknown transform op %s" % t.get("op"))
	return rest


## Every leaf field path of a nested dictionary: {"a": {"b": 1}, "c": 2} ->
## ["a.b", "c"]. An empty map is a leaf (so it can be written).
static func leaf_paths(fields: Dictionary, prefix: String = "") -> Array:
	var out: Array = []
	for key in fields:
		var path := str(key) if prefix.is_empty() else "%s.%s" % [prefix, key]
		var value: Variant = fields[key]
		if value is Dictionary and not (value as Dictionary).is_empty():
			out.append_array(leaf_paths(value, path))
		else:
			out.append(path)
	return out


## A dotted path with every segment that is not a plain identifier wrapped in
## backticks, as Firestore's field paths require ("stats.my-key" ->
## "stats.`my-key`").
static func quote_path(path: String) -> String:
	var out := PackedStringArray()
	for segment in path.split("."):
		out.append(segment if _is_simple(segment) else "`%s`" % segment.replace("\\", "\\\\").replace("`", "\\`"))
	return ".".join(out)


static func _is_simple(segment: String) -> bool:
	if segment.is_empty() or segment[0].is_valid_int():
		return false
	for ch in segment:
		if not (ch == "_" or (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or (ch >= "0" and ch <= "9")):
			return false
	return true


static func encode_fields(fields: Dictionary) -> Dictionary:
	var out := {}
	for key in fields:
		out[str(key)] = encode_value(fields[key])
	return out


static func encode_value(value: Variant) -> Dictionary:
	match typeof(value):
		TYPE_NIL:
			return {"nullValue": null}
		TYPE_BOOL:
			return {"booleanValue": value}
		TYPE_INT:
			return {"integerValue": str(value)}
		TYPE_FLOAT:
			return {"doubleValue": value}
		TYPE_STRING, TYPE_STRING_NAME:
			return {"stringValue": str(value)}
		TYPE_DICTIONARY:
			return {"mapValue": {"fields": encode_fields(value)}}
		TYPE_ARRAY, TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, \
		TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY:
			var values: Array = []
			for item in value:
				values.append(encode_value(item))
			return {"arrayValue": {"values": values}}
	return {"stringValue": str(value)}


static func decode_fields(fields: Variant) -> Dictionary:
	var out := {}
	if fields is Dictionary:
		for key in fields:
			out[key] = decode_value(fields[key])
	return out


static func decode_value(value: Variant) -> Variant:
	if not (value is Dictionary):
		return null
	if value.has("integerValue"):
		return int(str(value["integerValue"]))
	if value.has("doubleValue"):
		return float(value["doubleValue"])
	if value.has("booleanValue"):
		return bool(value["booleanValue"])
	if value.has("stringValue"):
		return str(value["stringValue"])
	if value.has("timestampValue"):
		return str(value["timestampValue"])
	if value.has("referenceValue"):
		return str(value["referenceValue"])
	if value.has("mapValue"):
		return decode_fields((value["mapValue"] as Dictionary).get("fields", {}))
	if value.has("arrayValue"):
		var out: Array = []
		for item in (value["arrayValue"] as Dictionary).get("values", []):
			out.append(decode_value(item))
		return out
	return null


## A failed Firestore REST reply as an [MSError] dictionary. Pure, for the tests.
static func translate(reply: Dictionary, source: String = "firestore") -> Dictionary:
	if bool(reply.get("network", false)):
		return MSError.make(MSError.NETWORK_ERROR, "no answer from Firestore (offline?)", source)
	var status := int(reply.get("status", 0))
	var error: Dictionary = reply.get("data", {}).get("error", {}) if reply.get("data", {}).get("error", {}) is Dictionary else {}
	var state := str(error.get("status", ""))
	var message := str(error.get("message", "HTTP %d" % status))
	var code := MSError.UNKNOWN
	match state:
		"PERMISSION_DENIED":
			code = MSError.PERMISSION_DENIED
		"UNAUTHENTICATED":
			code = MSError.NOT_READY
		"UNAVAILABLE", "DEADLINE_EXCEEDED", "RESOURCE_EXHAUSTED", "ABORTED", "INTERNAL":
			code = MSError.NETWORK_ERROR
		"INVALID_ARGUMENT", "FAILED_PRECONDITION", "NOT_FOUND", "ALREADY_EXISTS", "OUT_OF_RANGE":
			code = MSError.INVALID_ARGUMENT
		_:
			if status >= 500 or status == 429:
				code = MSError.NETWORK_ERROR
	var result := MSError.make(code, message, source, status)
	# Kept so a caller can tell "someone else wrote first, retry the
	# transaction" (ABORTED) and a failed precondition apart.
	result["status"] = state
	return result


func diagnostics() -> Dictionary:
	var report := super.diagnostics()
	report["database"] = str(config.firestore["database"]) if config != null else ""
	return report
