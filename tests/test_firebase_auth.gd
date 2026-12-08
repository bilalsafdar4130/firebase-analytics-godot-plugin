extends RefCounted
## Firebase Auth over REST: everything that does not need Firebase itself.
##
## The REST answers are simulated through [member MSHttp.fake], with the exact
## shapes Firebase sends (taken from its REST reference and checked against the
## Auth emulator). What this proves: the session is kept and restored without
## the network, a Google account that belongs to someone else is NEVER adopted
## silently, a deleted account signs the device out, and offline keeps the
## player signed in.

const PACKAGE := "com.example.game"


func run() -> Array[MSTestCase]:
	var cases: Array[MSTestCase] = []
	cases.append(await _config_is_read_and_checked())
	cases.append(await _project_comes_from_google_services())
	cases.append(await _errors_are_translated())
	cases.append(await _users_come_from_claims())
	cases.append(await _guest_sign_in_is_kept_across_restarts())
	cases.append(await _link_conflict_changes_nothing())
	cases.append(await _linking_keeps_the_uid())
	cases.append(await _deleted_account_signs_out_but_offline_does_not())
	cases.append(await _service_refuses_without_a_project())
	return cases


static func token(claims: Dictionary) -> String:
	var header := Marshalls.utf8_to_base64('{"alg":"none"}')
	var body := Marshalls.utf8_to_base64(JSON.stringify(claims))
	return "%s.%s.sig" % [_url(header), _url(body)]


static func _url(b64: String) -> String:
	return b64.replace("+", "-").replace("/", "_").replace("=", "")


static func guest_token(uid: String) -> String:
	return token({"user_id": uid, "exp": 4000000000, "firebase": {"identities": {}, "sign_in_provider": "anonymous"}})


static func google_token(uid: String, name := "Bolt Racer") -> String:
	return token({
		"user_id": uid, "exp": 4000000000, "name": name, "email": "bolt@example.com",
		"firebase": {"identities": {"google.com": ["1234"], "email": ["bolt@example.com"]}, "sign_in_provider": "google.com"},
	})


## An auth service wired to a fake transport, not in any tree.
static func make_auth(fake: Callable, extra := {}) -> MSFirebaseAuth:
	var section := {"enabled": true}
	section.merge(extra, true)
	var auth := MSFirebaseAuth.new()
	auth.config = MSConfig.from_dictionary({"firebase_auth": section})
	auth.log = MSLog.new()
	auth.log.level = MSLog.Level.NONE  # failures here are on purpose; CI fails on any ERROR line
	auth.service_name = "firebase_auth"
	auth.project = MSFirebaseProject.new()
	auth.project.project_id = "demo-project"
	auth.project.api_key = "demo-key"
	auth.http = MSHttp.new()
	auth.http.fake = fake
	return auth


static func free_auth(auth: MSFirebaseAuth) -> void:
	auth.sign_out()
	auth.http.free()
	auth.free()


func _config_is_read_and_checked() -> MSTestCase:
	var test := MSTestCase.new("[firebase_auth] and [firestore] are read and checked")
	var config := MSConfig.from_dictionary({
		"firebase_auth": {"enabled": "true", "google_services_path": "res://g.json"},
		"firestore": {"enabled": true},
	})
	test.is_empty_array(config.errors, "a valid pair has no errors")
	test.equals(config.firebase_auth["enabled"], true, "a quoted boolean is coerced")
	test.equals(config.firebase_auth["google_services_path"], "res://g.json", "the editor path")
	test.equals(config.firestore["database"], "(default)", "the default database")
	var alone := MSConfig.from_dictionary({"firestore": {"enabled": true}})
	test.contains(alone.errors, "firestore/enabled needs firebase_auth/enabled", "Firestore needs Auth")
	var off := MSConfig.from_dictionary({})
	test.equals(off.firebase_auth["enabled"], false, "off by default")
	test.equals(off.firestore["enabled"], false, "Firestore off by default")
	return test


func _project_comes_from_google_services() -> MSTestCase:
	var test := MSTestCase.new("the project id and API key come from google-services.json")
	var json := {
		"project_info": {"project_id": "my-project", "project_number": "1"},
		"client": [
			{"client_info": {"android_client_info": {"package_name": "com.other"}}, "api_key": [{"current_key": "KEY-OTHER"}]},
			{"client_info": {"android_client_info": {"package_name": PACKAGE}}, "api_key": [{"current_key": "KEY-MINE"}]},
		],
	}
	var mine := MSFirebaseProject.from_google_services(json, PACKAGE)
	test.equals(mine["project_id"], "my-project", "project id")
	test.equals(mine["api_key"], "KEY-MINE", "this package's key")
	test.equals(MSFirebaseProject.from_google_services(json, "")["api_key"], "KEY-OTHER", "no package: the first")
	test.equals(MSFirebaseProject.from_google_services(json, "com.absent")["api_key"], "", "an unknown package: nothing")
	return test


func _errors_are_translated() -> MSTestCase:
	var test := MSTestCase.new("Firebase Auth errors become the SDK's codes")
	var cases := {
		"FEDERATED_USER_ID_ALREADY_LINKED": MSError.CREDENTIAL_IN_USE,
		"CREDENTIAL_TOO_OLD_LOGIN_AGAIN": MSError.REQUIRES_RECENT_LOGIN,
		"OPERATION_NOT_ALLOWED : The identity provider configuration is disabled.": MSError.INVALID_CONFIGURATION,
		"ADMIN_ONLY_OPERATION": MSError.INVALID_CONFIGURATION,
		"TOKEN_EXPIRED": MSError.ACCOUNT_GONE,
		"USER_NOT_FOUND": MSError.ACCOUNT_GONE,
		"INVALID_IDP_RESPONSE : Invalid Idp Response": MSError.INVALID_ARGUMENT,
		"TOO_MANY_ATTEMPTS_TRY_LATER": MSError.THROTTLED,
		"API key not valid. Please pass a valid API key.": MSError.INVALID_CONFIGURATION,
	}
	for message in cases:
		var reply := {"ok": false, "status": 400, "network": false, "data": {"error": {"message": message}}}
		test.equals(MSFirebaseAuth.translate(reply)["code"], cases[message], message)
	test.equals(MSFirebaseAuth.translate({"network": true})["code"], MSError.NETWORK_ERROR, "offline")
	test.equals(MSFirebaseAuth.translate({"status": 503, "data": {}})["code"], MSError.NETWORK_ERROR, "a 503 is retryable")
	var grant := {"status": 400, "data": {"error": "invalid_grant", "error_description": "INVALID_REFRESH_TOKEN"}}
	test.equals(MSFirebaseAuth.translate(grant)["code"], MSError.ACCOUNT_GONE, "securetoken's own error shape")
	test.check(not MSError.is_recoverable(MSError.CREDENTIAL_IN_USE), "credential in use is not retryable")
	return test


func _users_come_from_claims() -> MSTestCase:
	var test := MSTestCase.new("the user is read from the Firebase token's claims")
	var guest := MSFirebaseAuth.user_from_claims(MSGoogleSignIn.decode_claims(guest_token("g1")))
	test.equals(guest["uid"], "g1", "guest uid")
	test.equals(guest["anonymous"], true, "a guest is anonymous")
	test.equals(guest["providers"], [], "a guest has no providers")
	var google := MSFirebaseAuth.user_from_claims(MSGoogleSignIn.decode_claims(google_token("u1")))
	test.equals(google["anonymous"], false, "a Google user is not anonymous")
	test.equals(google["providers"], ["google.com"], "providers (email is not one)")
	test.equals(google["display_name"], "Bolt Racer", "Google's name")
	test.equals(MSFirebaseAuth.user_from_claims({}), {}, "no claims, no user")
	return test


func _guest_sign_in_is_kept_across_restarts() -> MSTestCase:
	var test := MSTestCase.new("a guest sign-in is kept and restored with no network")
	var calls: Array = []
	var auth := make_auth(func(_m, url, _h, _b):
		calls.append(url)
		return {"status": 200, "body": {"idToken": guest_token("guest-1"), "refreshToken": "r1", "expiresIn": "3600", "localId": "guest-1"}})
	var result: Dictionary = await auth.sign_in_anonymously()
	test.equals(result.get("ok"), true, "the guest is signed in")
	test.equals(auth.get_uid(), "guest-1", "the uid")
	test.check(auth.is_anonymous(), "and is anonymous")
	test.check(str(calls[0]).contains("accounts:signUp?key=demo-key"), "signUp with the API key")

	var offline := make_auth(func(_m, _u, _h, _b): return {"status": 0})
	offline._load_session()
	test.equals(offline.get_uid(), "guest-1", "restored on the next launch, offline")
	var token: Dictionary = await offline.get_id_token()
	test.equals(token.get("ok"), true, "the stored token is still fresh, no refresh needed")
	offline.http.free()
	offline.free()
	free_auth(auth)
	test.check(not FileAccess.file_exists(MSFirebaseAuth.SESSION_PATH), "sign-out removes the stored session")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(MSFirebaseAuth.KEY_PATH))
	return test


func _link_conflict_changes_nothing() -> MSTestCase:
	var test := MSTestCase.new("a Google account that belongs to someone else is never adopted")
	var step := [0]
	var auth := make_auth(func(_m, url, _h, _b):
		step[0] += 1
		if str(url).contains("signUp"):
			return {"status": 200, "body": {"idToken": guest_token("guest-2"), "refreshToken": "r", "expiresIn": "3600"}}
		# Firebase's real answer: 200, an errorMessage, no tokens.
		return {"status": 200, "body": {"errorMessage": "FEDERATED_USER_ID_ALREADY_LINKED", "federatedId": "https://accounts.google.com/1234"}})
	await auth.sign_in_anonymously()
	var result: Dictionary = await auth.link_with_google("google-id-token")
	test.equals(result.get("ok"), false, "the link fails")
	test.equals(result.get("code"), MSError.CREDENTIAL_IN_USE, "as CREDENTIAL_IN_USE")
	test.equals(auth.get_uid(), "guest-2", "the guest is still the guest")
	test.check(auth.is_anonymous(), "and still anonymous")
	free_auth(auth)
	return test


func _linking_keeps_the_uid() -> MSTestCase:
	var test := MSTestCase.new("linking Google to a guest keeps the uid")
	var bodies: Array = []
	var auth := make_auth(func(_m, url, _h, body):
		bodies.append(body)
		if str(url).contains("signUp"):
			return {"status": 200, "body": {"idToken": guest_token("guest-3"), "refreshToken": "r", "expiresIn": "3600"}}
		return {"status": 200, "body": {"idToken": google_token("guest-3"), "refreshToken": "r2", "expiresIn": "3600", "localId": "guest-3", "displayName": "Bolt Racer"}})
	await auth.sign_in_anonymously()
	var result: Dictionary = await auth.link_with_google("google-id-token")
	test.equals(result.get("ok"), true, "linked")
	test.equals(auth.get_uid(), "guest-3", "same uid")
	test.check(not auth.is_anonymous(), "no longer a guest")
	test.check(auth.has_provider("google.com"), "Google is a provider")
	var sent: Dictionary = JSON.parse_string(str(bodies[1]))
	test.check(sent.has("idToken"), "the guest's token is sent, which is what makes it a link")
	test.check(str(sent["postBody"]).contains("providerId=google.com"), "as a Google credential")
	free_auth(auth)
	return test


func _deleted_account_signs_out_but_offline_does_not() -> MSTestCase:
	var test := MSTestCase.new("an account deleted elsewhere signs out; offline does not")
	var mode := ["gone"]
	var auth := make_auth(func(_m, url, _h, _b):
		if str(url).contains("signUp"):
			# An already-expired token, so the next request must refresh.
			return {"status": 200, "body": {"idToken": token({"user_id": "g4", "exp": 1, "firebase": {"sign_in_provider": "anonymous"}}), "refreshToken": "r", "expiresIn": "3600"}}
		if mode[0] == "offline":
			return {"status": 0}
		return {"status": 400, "body": {"error": {"message": "USER_NOT_FOUND"}}})
	await auth.sign_in_anonymously()
	mode[0] = "offline"
	var offline: Dictionary = await auth.get_id_token()
	test.equals(offline.get("code"), MSError.NETWORK_ERROR, "offline: a network error")
	test.check(auth.is_signed_in(), "offline keeps the player signed in")
	mode[0] = "gone"
	var gone: Dictionary = await auth.get_id_token()
	test.equals(gone.get("code"), MSError.ACCOUNT_GONE, "deleted: ACCOUNT_GONE")
	test.check(not auth.is_signed_in(), "and the device is signed out")
	free_auth(auth)
	return test


func _service_refuses_without_a_project() -> MSTestCase:
	var test := MSTestCase.new("without a project id, Auth refuses politely")
	var auth := make_auth(func(_m, _u, _h, _b): return {"status": 200, "body": {}})
	auth.project = MSFirebaseProject.new()
	var result: Dictionary = await auth.sign_in_anonymously()
	test.equals(result.get("code"), MSError.INVALID_CONFIGURATION, "INVALID_CONFIGURATION, not a crash")
	test.equals(result.get("ok"), false, "ok is false")
	var off := make_auth(func(_m, _u, _h, _b): return {"status": 200, "body": {}}, {"enabled": false})
	test.equals((await off.sign_in_anonymously()).get("code"), MSError.SERVICE_DISABLED, "switched off: SERVICE_DISABLED")
	auth.http.free()
	auth.free()
	off.http.free()
	off.free()
	return test
