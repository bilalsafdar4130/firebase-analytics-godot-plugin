extends RefCounted
## Firestore over REST: the value mapping, the write format and the error
## vocabulary, plus a document read through a simulated transport.

const TestAuth := preload("res://tests/test_firebase_auth.gd")

const ROOT := "projects/p/databases/(default)/documents"


func run() -> Array[MSTestCase]:
	var cases: Array[MSTestCase] = []
	cases.append(await _values_round_trip())
	cases.append(await _writes_merge_leaf_by_leaf())
	cases.append(await _transforms_and_masks())
	cases.append(await _field_paths_are_quoted())
	cases.append(await _errors_are_translated())
	cases.append(await _reads_through_the_transport())
	return cases


func _values_round_trip() -> MSTestCase:
	var test := MSTestCase.new("Godot values survive a trip through Firestore's JSON")
	var value := {
		"name": "BOLT", "level": 12, "ratio": 0.5, "on": true, "nothing": null,
		"big": 9007199254740993, "tags": ["a", "b"], "nested": {"wins": 3, "empty": {}},
	}
	var encoded := MSFirestore.encode_fields(value)
	test.equals(encoded["level"], {"integerValue": "12"}, "integers travel as strings, as Firestore wants")
	test.equals(encoded["big"], {"integerValue": "9007199254740993"}, "no 53-bit rounding")
	# Through real JSON text, the way it crosses the network.
	var back := MSFirestore.decode_fields(JSON.parse_string(JSON.stringify(encoded)))
	test.equals(back, value, "decoded back to the same dictionary")
	test.equals(typeof(back["level"]), TYPE_INT, "an int comes back an int")
	test.equals(MSFirestore.decode_value({"timestampValue": "2026-12-08T10:00:00Z"}), "2026-12-08T10:00:00Z", "timestamps as text")
	return test


func _writes_merge_leaf_by_leaf() -> MSTestCase:
	var test := MSTestCase.new("a write touches only the fields it names")
	var rest := MSFirestore.write_to_rest({"path": "users/u1", "set": {"displayName": "BOLT", "stats": {"wins": 3}}}, ROOT)
	test.equals(rest["update"]["name"], ROOT + "/users/u1", "the full document name")
	var mask: Array = rest["updateMask"]["fieldPaths"]
	mask.sort()
	test.equals(mask, ["displayName", "stats.wins"], "the mask is every leaf: other stats survive")
	test.check(not rest.has("currentDocument"), "no precondition unless asked")
	var deleted := MSFirestore.write_to_rest({"path": "users/u1", "delete": true}, ROOT)
	test.equals(deleted, {"delete": ROOT + "/users/u1"}, "a delete")
	return test


func _transforms_and_masks() -> MSTestCase:
	var test := MSTestCase.new("transforms, explicit masks and preconditions")
	var rest := MSFirestore.write_to_rest({
		"path": "users/u1",
		"set": {"inventory": {"slots": {"head": "cap"}}},
		"mask": ["inventory.slots"],
		"exists": false,
		"transforms": [
			{"field": "createdAt", "op": "server_time"},
			{"field": "coins", "op": "increment", "value": 25},
			{"field": "stage", "op": "maximum", "value": 7},
			{"field": "unlocked", "op": "union", "value": ["crown"]},
		],
	}, ROOT)
	test.equals(rest["updateMask"]["fieldPaths"], ["inventory.slots"], "a map listed in the mask is replaced whole")
	test.equals(rest["currentDocument"], {"exists": false}, "create-only precondition")
	var t: Array = rest["updateTransforms"]
	test.equals(t[0], {"fieldPath": "createdAt", "setToServerValue": "REQUEST_TIME"}, "server time")
	test.equals(t[1], {"fieldPath": "coins", "increment": {"integerValue": "25"}}, "increment")
	test.equals(t[2], {"fieldPath": "stage", "maximum": {"integerValue": "7"}}, "maximum")
	test.equals(t[3], {"fieldPath": "unlocked", "appendMissingElements": {"values": [{"stringValue": "crown"}]}}, "union")
	return test


func _field_paths_are_quoted() -> MSTestCase:
	var test := MSTestCase.new("field paths are quoted where Firestore needs it")
	test.equals(MSFirestore.quote_path("stats.wins"), "stats.wins", "plain")
	test.equals(MSFirestore.quote_path("marks.ab-12"), "marks.`ab-12`", "a dash")
	test.equals(MSFirestore.quote_path("marks.9lives"), "marks.`9lives`", "a leading digit")
	test.equals(MSFirestore.quote_path("a.b`c"), "a.`b\\`c`", "a backtick is escaped")
	return test


func _errors_are_translated() -> MSTestCase:
	var test := MSTestCase.new("Firestore errors become the SDK's codes")
	var cases := {
		"PERMISSION_DENIED": MSError.PERMISSION_DENIED,
		"UNAVAILABLE": MSError.NETWORK_ERROR,
		"DEADLINE_EXCEEDED": MSError.NETWORK_ERROR,
		"ABORTED": MSError.NETWORK_ERROR,
		"INVALID_ARGUMENT": MSError.INVALID_ARGUMENT,
	}
	for state in cases:
		var error := MSFirestore.translate({"status": 400, "data": {"error": {"status": state, "message": "x"}}})
		test.equals(error["code"], cases[state], state)
		test.equals(error["status"], state, "the raw status is kept for " + state)
	test.equals(MSFirestore.translate({"network": true})["code"], MSError.NETWORK_ERROR, "offline")
	test.check(not MSError.is_recoverable(MSError.PERMISSION_DENIED), "permission denied is not retryable")
	return test


func _reads_through_the_transport() -> MSTestCase:
	var test := MSTestCase.new("a document is read with the player's token, and a missing one is not an error")
	var seen: Array = []
	var auth := TestAuth.make_auth(func(_m, url, headers, _b):
		seen.append([url, headers])
		if str(url).contains("signUp"):
			return {"status": 200, "body": {"idToken": TestAuth.guest_token("u9"), "refreshToken": "r", "expiresIn": "3600"}}
		if str(url).ends_with("/missing"):
			return {"status": 404, "body": {"error": {"status": "NOT_FOUND"}}}
		return {"status": 200, "body": {"name": "x", "fields": {"displayName": {"stringValue": "BOLT"}}, "updateTime": "t"}})
	await auth.sign_in_anonymously()
	var store := MSFirestore.new()
	store.config = MSConfig.from_dictionary({"firebase_auth": {"enabled": true}, "firestore": {"enabled": true}})
	store.log = auth.log
	store.service_name = "firestore"
	store.auth = auth
	store.http = auth.http
	var doc: Dictionary = await store.get_document("games/g/users/u9")
	test.equals(doc.get("exists"), true, "found")
	test.equals(doc.get("data"), {"displayName": "BOLT"}, "decoded")
	var last: Array = seen[seen.size() - 1]
	test.check(str(last[0]).begins_with("https://firestore.googleapis.com/v1/projects/demo-project/databases/(default)/documents/games/g/users/u9"), "the document URL")
	test.contains(last[1], "Authorization: Bearer ", "sent with the Firebase ID token")
	var found := MSFirestore.read_batch_get([{"found": {"name": "x", "fields": {"n": {"integerValue": "4"}}, "updateTime": "t"}, "readTime": "r"}])
	test.equals(found.get("data"), {"n": 4}, "a transactional read that found the document")
	test.equals(MSFirestore.read_batch_get([{"missing": "x", "readTime": "r"}]).get("exists"), false, "a transactional read of a missing document")
	var missing: Dictionary = await store.get_document("games/g/users/missing")
	test.equals(missing.get("ok"), true, "a missing document is ok")
	test.equals(missing.get("exists"), false, "and does not exist")
	store.free()
	TestAuth.free_auth(auth)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(MSFirebaseAuth.KEY_PATH))
	return test
