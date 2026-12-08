class_name MSFirebaseAuth
extends MSService
## Firebase Authentication. Reached as `MobileServices.auth`.
##
##     if not MobileServices.auth.is_signed_in():
##         var r := await MobileServices.auth.sign_in_anonymously()   # "Play as guest"
##     # later, from a button:
##     MobileServices.google.sign_in()   ->  signed_in(account)
##     var r := await MobileServices.auth.link_with_google(account["id_token"])
##     if r["code"] == MSError.CREDENTIAL_IN_USE: ask the player whose progress to keep
##
## REST, NOT A NATIVE SDK. Every call is an HTTPS request to Firebase's public
## Auth REST API (identitytoolkit / securetoken), made from GDScript:
## - nothing is added to the APK and nothing starts with the app, so a low-end
##   phone pays no start-up time or memory for it;
## - it runs the same in the editor, on desktop and on a phone;
## - the Google ID token comes from [MSGoogleSignIn] (Credential Manager), which
##   is the same token the Firebase Android SDK would exchange.
##
## THE SESSION SURVIVES RESTARTS WITHOUT THE NETWORK. The refresh token and the
## last ID token are kept in `user://mobile_services_auth.cfg`, encrypted with a
## per-install key. On the next launch [method is_signed_in] is true straight
## away, offline included; a fresh ID token is fetched only when a request
## needs one ([method get_id_token]). An account deleted or disabled elsewhere
## is noticed on that refresh: the session is cleared and [signal user_changed]
## fires with `{}`.
##
## EVERY ASYNC METHOD ANSWERS WITH A DICTIONARY, never by throwing:
## `{"ok": true, "user": {...}}`, or an [MSError] dictionary with `"ok": false`.
## Nothing here touches the scene tree but this node, so the answers are safe to
## use on the main thread directly (GDScript `await` resumes there).

## Fired on sign-in, sign-out, linking, a profile change and an account that
## disappeared. `{}` means signed out.
signal user_changed(user: Dictionary)

const SESSION_PATH := "user://mobile_services_auth.cfg"
const KEY_PATH := "user://.mobile_services_auth_key"
## An ID token lives an hour; refresh it when it has less than this left.
const REFRESH_MARGIN := 300

## The keys of the user dictionary.
const KEY_UID := "uid"
const KEY_ANONYMOUS := "anonymous"
const KEY_PROVIDERS := "providers"      ## e.g. ["google.com"]; [] for a guest
const KEY_DISPLAY_NAME := "display_name"
const KEY_EMAIL := "email"
const KEY_PHOTO_URL := "photo_url"

var http: MSHttp = null
var project: MSFirebaseProject = null

var _user: Dictionary = {}
var _id_token := ""
var _refresh_token := ""
var _expires_at := 0
var _refreshing := false
signal _refresh_done(result: Dictionary)


func is_enabled() -> bool:
	return config != null and bool(config.firebase_auth["enabled"])


## No native half: available whenever the project id and API key are known.
func is_available() -> bool:
	return project != null and project.is_valid()


func guard(what: String) -> Dictionary:
	if not is_enabled():
		return MSError.make(
			MSError.SERVICE_DISABLED,
			"cannot %s: firebase_auth is switched off in mobile_services.cfg." % what,
			service_name
		)
	if not is_available():
		return MSError.make(
			MSError.INVALID_CONFIGURATION,
			(
				"cannot %s: no Firebase project id / API key. Export with google-services.json "
				+ "in android/build, or set firebase_auth/google_services_path for the editor."
			) % what,
			service_name
		)
	return {}


func setup() -> void:
	if not is_enabled():
		return
	if project == null:
		project = MSFirebaseProject.load_for(config)
	if http == null:
		http = MSHttp.new()
		http.name = "http"
		add_child(http)
	http.timeout_seconds = float(config.firebase_auth["timeout_seconds"])
	if not is_available():
		record(guard("start"))
		return
	_load_session()
	_started = true


# --- State --------------------------------------------------------------

func is_signed_in() -> bool:
	return not _user.is_empty()


## A copy of the signed-in user, or `{}`.
func get_user() -> Dictionary:
	return _user.duplicate(true)


## The Firebase uid: the player's stable id. "" when signed out.
func get_uid() -> String:
	return str(_user.get(KEY_UID, ""))


func is_anonymous() -> bool:
	return bool(_user.get(KEY_ANONYMOUS, false))


func has_provider(provider_id: String) -> bool:
	return (_user.get(KEY_PROVIDERS, []) as Array).has(provider_id)


# --- Signing in ---------------------------------------------------------

## "Play as guest": a new anonymous Firebase user. Needs the Anonymous provider
## enabled in the Firebase console (INVALID_CONFIGURATION otherwise).
func sign_in_anonymously() -> Dictionary:
	var problem := guard("sign in as a guest")
	if not problem.is_empty():
		return _failed(problem)
	if not bool(config.firebase_auth["anonymous"]):
		return _failed(fail(MSError.INVALID_CONFIGURATION, "firebase_auth/anonymous is false"))
	var reply := await _post_auth("accounts:signUp", {"returnSecureToken": true})
	if not reply["ok"]:
		return _failed(record(translate(reply, service_name)))
	return _adopt(reply["data"])


## Signs in with a Google ID token (from [MSGoogleSignIn]). Creates the
## Firebase user the first time this Google account is seen. Replaces any
## current session: to keep a guest's progress, use [method link_with_google].
func sign_in_with_google(google_id_token: String) -> Dictionary:
	var problem := guard("sign in with Google")
	if not problem.is_empty():
		return _failed(problem)
	if google_id_token.is_empty():
		return _failed(fail(MSError.INVALID_ARGUMENT, "no Google ID token"))
	var reply := await _post_auth("accounts:signInWithIdp", _idp_body(google_id_token, ""))
	var error := _idp_error(reply)
	if not error.is_empty():
		return _failed(error)
	return _adopt(reply["data"])


## Adds Google to the signed-in user (normally a guest), keeping the uid and so
## every piece of data keyed on it. If that Google account already belongs to
## another Firebase user the answer is CREDENTIAL_IN_USE and nothing changes:
## the game asks the player which progress to keep, then calls
## [method sign_in_with_google] with the same token if they pick the other one.
func link_with_google(google_id_token: String) -> Dictionary:
	var problem := guard("link Google")
	if not problem.is_empty():
		return _failed(problem)
	if not is_signed_in():
		return _failed(fail(MSError.NOT_READY, "nobody is signed in to link Google to"))
	var token := await get_id_token()
	if not token["ok"]:
		return token
	var reply := await _post_auth(
		"accounts:signInWithIdp", _idp_body(google_id_token, str(token["token"]))
	)
	var error := _idp_error(reply)
	if not error.is_empty():
		return _failed(error)
	if str(reply["data"].get("localId", "")) != get_uid():
		# Firebase answered with a different user: never switch silently.
		return _failed(fail(MSError.CREDENTIAL_IN_USE, "that Google account belongs to another player"))
	return _adopt(reply["data"])


## Forgets the session on this device. Nothing is sent: Firebase has no
## server-side sign-out for a refresh token, and none is needed.
func sign_out() -> void:
	var had := is_signed_in()
	_clear_session()
	if had:
		log.info(service_name, "signed out")
		user_changed.emit({})


## Sets the Firebase profile's display name. The game validates it first.
func update_display_name(display_name: String) -> Dictionary:
	var token := await get_id_token()
	if not token["ok"]:
		return token
	var reply := await _post_auth("accounts:update", {
		"idToken": token["token"], "displayName": display_name, "returnSecureToken": true,
	})
	if not reply["ok"]:
		return _failed(record(translate(reply, service_name)))
	_user[KEY_DISPLAY_NAME] = display_name
	var data: Dictionary = reply["data"]
	if data.has("idToken"):
		_take_tokens(str(data["idToken"]), str(data.get("refreshToken", _refresh_token)), data.get("expiresIn", 3600))
	_save_session()
	user_changed.emit(get_user())
	return {"ok": true, "user": get_user()}


## Deletes the Firebase user. Delete the player's DATA first (Firestore): once
## the user is gone the security rules no longer let anyone delete it.
## REQUIRES_RECENT_LOGIN: sign in again (Google) and call this again.
func delete_account() -> Dictionary:
	var token := await get_id_token(true)
	if not token["ok"]:
		return token
	var reply := await _post_auth("accounts:delete", {"idToken": token["token"]})
	if not reply["ok"]:
		var error := translate(reply, service_name)
		if error["code"] == MSError.ACCOUNT_GONE:
			sign_out()
			return {"ok": true, "user": {}}
		return _failed(record(error))
	log.info(service_name, "account deleted")
	sign_out()
	return {"ok": true, "user": {}}


# --- Tokens -------------------------------------------------------------

## The Firebase ID token for a request (Firestore's `Authorization: Bearer`).
## Refreshed when it is within five minutes of expiring, or when `force` is set.
## Concurrent callers share one refresh. Answers `{"ok": true, "token": ...}`.
func get_id_token(force: bool = false) -> Dictionary:
	if not is_signed_in():
		return _failed(MSError.make(MSError.NOT_READY, "nobody is signed in", service_name))
	var now := int(Time.get_unix_time_from_system())
	if not force and not _id_token.is_empty() and _expires_at - REFRESH_MARGIN > now:
		return {"ok": true, "token": _id_token}
	if _refreshing:
		return await _refresh_done
	_refreshing = true
	var result := await _refresh()
	_refreshing = false
	_refresh_done.emit(result)
	return result


func _refresh() -> Dictionary:
	var problem := guard("refresh the sign-in")
	if not problem.is_empty():
		return _failed(problem)
	var reply := await http.send(
		HTTPClient.METHOD_POST,
		_url("securetoken.googleapis.com", "v1/token"),
		PackedStringArray(["Content-Type: application/x-www-form-urlencoded"]),
		MSHttp.form({"grant_type": "refresh_token", "refresh_token": _refresh_token})
	)
	if not reply["ok"]:
		var error := translate(reply, service_name)
		if error["code"] == MSError.ACCOUNT_GONE:
			log.warn(service_name, "the account no longer exists; signing out on this device")
			sign_out()
		return _failed(record(error))
	var data: Dictionary = reply["data"]
	_take_tokens(str(data.get("id_token", "")), str(data.get("refresh_token", _refresh_token)), data.get("expires_in", 3600))
	_user.merge(user_from_claims(MSGoogleSignIn.decode_claims(_id_token)), true)
	_save_session()
	return {"ok": true, "token": _id_token}


# --- Helpers ------------------------------------------------------------

func _url(host: String, path: String) -> String:
	var emulator := str(config.firebase_auth["emulator_host"]).strip_edges()
	var base := ("http://%s/%s" % [emulator, host]) if not emulator.is_empty() else ("https://" + host)
	return "%s/%s?key=%s" % [base, path, project.api_key.uri_encode()]


func _post_auth(method: String, body: Dictionary) -> Dictionary:
	return await http.send(
		HTTPClient.METHOD_POST,
		_url("identitytoolkit.googleapis.com", "v1/" + method),
		PackedStringArray(["Content-Type: application/json"]),
		JSON.stringify(body)
	)


static func _idp_body(google_id_token: String, firebase_id_token: String) -> Dictionary:
	var body := {
		"postBody": MSHttp.form({"id_token": google_id_token, "providerId": "google.com"}),
		"requestUri": "http://localhost",
		"returnSecureToken": true,
		"returnIdpCredential": true,
	}
	if not firebase_id_token.is_empty():
		body["idToken"] = firebase_id_token
	return body


## signInWithIdp can answer 200 with an `errorMessage` and no tokens (a Google
## account already linked elsewhere), so success is checked by content too.
func _idp_error(reply: Dictionary) -> Dictionary:
	if not reply["ok"]:
		return record(translate(reply, service_name))
	var data: Dictionary = reply["data"]
	var message := str(data.get("errorMessage", ""))
	if not message.is_empty():
		return record(MSError.make(_auth_code(message), message, service_name))
	if str(data.get("idToken", "")).is_empty():
		return record(MSError.make(MSError.UNKNOWN, "Firebase sent no session", service_name))
	return {}


func _adopt(data: Dictionary) -> Dictionary:
	_take_tokens(str(data.get("idToken", "")), str(data.get("refreshToken", "")), data.get("expiresIn", 3600))
	var claims := MSGoogleSignIn.decode_claims(_id_token)
	var user := user_from_claims(claims)
	if user.is_empty():
		user = {KEY_UID: str(data.get("localId", "")), KEY_ANONYMOUS: true, KEY_PROVIDERS: []}
	# The profile Firebase returned (Google's name and picture on first sign-in).
	for pair in [[KEY_DISPLAY_NAME, "displayName"], [KEY_EMAIL, "email"], [KEY_PHOTO_URL, "photoUrl"]]:
		var value := str(data.get(pair[1], ""))
		if not value.is_empty():
			user[pair[0]] = value
		elif _user.get(KEY_UID, "") == user[KEY_UID] and _user.has(pair[0]):
			user[pair[0]] = _user[pair[0]]
	_user = user
	_save_session()
	log.info(service_name, "signed in (%s)" % ("guest" if is_anonymous() else ", ".join(user[KEY_PROVIDERS])))
	user_changed.emit(get_user())
	return {"ok": true, "user": get_user()}


func _take_tokens(id_token: String, refresh_token: String, expires_in: Variant) -> void:
	_id_token = id_token
	if not refresh_token.is_empty():
		_refresh_token = refresh_token
	var claims := MSGoogleSignIn.decode_claims(id_token)
	var exp := int(claims.get("exp", 0))
	if exp <= 0:
		exp = int(Time.get_unix_time_from_system()) + int(str(expires_in).to_int() if expires_in is String else expires_in)
	_expires_at = exp


static func _failed(error: Dictionary) -> Dictionary:
	var copy := error.duplicate()
	copy["ok"] = false
	return copy


## The user dictionary from a Firebase ID token's claims (not verified here:
## Firebase verifies the token on every request it is sent with).
static func user_from_claims(claims: Dictionary) -> Dictionary:
	var uid := str(claims.get("user_id", claims.get("sub", "")))
	if uid.is_empty():
		return {}
	var firebase: Dictionary = claims.get("firebase", {}) if claims.get("firebase", {}) is Dictionary else {}
	var identities: Dictionary = firebase.get("identities", {}) if firebase.get("identities", {}) is Dictionary else {}
	var providers: Array = []
	for provider in identities:
		if str(provider) != "email":
			providers.append(str(provider))
	providers.sort()
	var user := {
		KEY_UID: uid,
		KEY_ANONYMOUS: providers.is_empty() and str(firebase.get("sign_in_provider", "")) == "anonymous",
		KEY_PROVIDERS: providers,
	}
	if claims.has("name"):
		user[KEY_DISPLAY_NAME] = str(claims["name"])
	if claims.has("email"):
		user[KEY_EMAIL] = str(claims["email"])
	if claims.has("picture"):
		user[KEY_PHOTO_URL] = str(claims["picture"])
	return user


## A failed Auth REST reply as an [MSError] dictionary. Pure, for the tests.
static func translate(reply: Dictionary, source: String = "firebase_auth") -> Dictionary:
	if bool(reply.get("network", false)):
		return MSError.make(MSError.NETWORK_ERROR, "no answer from Firebase (offline?)", source)
	var status := int(reply.get("status", 0))
	var data: Dictionary = reply.get("data", {})
	var error: Variant = data.get("error", {})
	var message := ""
	if error is Dictionary:
		message = str(error.get("message", ""))
	elif error is String:
		# securetoken answers {"error": "invalid_grant", "error_description": ...}
		message = str(data.get("error_description", error))
	if message.is_empty():
		message = "HTTP %d" % status
	var code := _auth_code(message)
	if code == MSError.UNKNOWN and status >= 500:
		code = MSError.NETWORK_ERROR
	return MSError.make(code, message, source, status)


static func _auth_code(message: String) -> String:
	var word := message.strip_edges().split(" ")[0].split(":")[0].to_upper()
	match word:
		"OPERATION_NOT_ALLOWED", "ADMIN_ONLY_OPERATION", "CONFIGURATION_NOT_FOUND", "PROJECT_NOT_FOUND", \
		"API", "INVALID_API_KEY":
			return MSError.INVALID_CONFIGURATION
		"FEDERATED_USER_ID_ALREADY_LINKED", "CREDENTIAL_ALREADY_IN_USE", "EMAIL_EXISTS":
			return MSError.CREDENTIAL_IN_USE
		"CREDENTIAL_TOO_OLD_LOGIN_AGAIN":
			return MSError.REQUIRES_RECENT_LOGIN
		"TOKEN_EXPIRED", "USER_DISABLED", "USER_NOT_FOUND", "INVALID_REFRESH_TOKEN", "INVALID_GRANT", \
		"INVALID_ID_TOKEN":
			return MSError.ACCOUNT_GONE
		"INVALID_IDP_RESPONSE":
			return MSError.INVALID_ARGUMENT
		"TOO_MANY_ATTEMPTS_TRY_LATER", "QUOTA_EXCEEDED":
			return MSError.THROTTLED
	if message.begins_with("API key not valid"):
		return MSError.INVALID_CONFIGURATION
	return MSError.UNKNOWN


# --- The stored session -------------------------------------------------

func _secret() -> String:
	if FileAccess.file_exists(KEY_PATH):
		var existing := FileAccess.get_file_as_string(KEY_PATH).strip_edges()
		if existing.length() >= 32:
			return existing
	var crypto := Crypto.new()
	var secret := crypto.generate_random_bytes(32).hex_encode()
	var file := FileAccess.open(KEY_PATH, FileAccess.WRITE)
	if file != null:
		file.store_string(secret)
		file.close()
	return secret


func _save_session() -> void:
	var file := ConfigFile.new()
	file.set_value("session", "refresh_token", _refresh_token)
	file.set_value("session", "id_token", _id_token)
	file.set_value("session", "expires_at", _expires_at)
	file.set_value("session", "user", JSON.stringify(_user))
	var err := file.save_encrypted_pass(SESSION_PATH, _secret())
	if err != OK:
		log.warn(service_name, "could not keep the sign-in on this device (error %d)" % err)


func _load_session() -> void:
	if not FileAccess.file_exists(SESSION_PATH):
		return
	var file := ConfigFile.new()
	if file.load_encrypted_pass(SESSION_PATH, _secret()) != OK:
		log.warn(service_name, "the stored sign-in could not be read; signed out")
		_clear_session()
		return
	_refresh_token = str(file.get_value("session", "refresh_token", ""))
	_id_token = str(file.get_value("session", "id_token", ""))
	_expires_at = int(file.get_value("session", "expires_at", 0))
	var parsed: Variant = JSON.parse_string(str(file.get_value("session", "user", "{}")))
	_user = parsed if parsed is Dictionary and not _refresh_token.is_empty() else {}
	if not _user.is_empty():
		log.info(service_name, "restored the sign-in from this device")


func _clear_session() -> void:
	_user = {}
	_id_token = ""
	_refresh_token = ""
	_expires_at = 0
	if FileAccess.file_exists(SESSION_PATH):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(SESSION_PATH))


func diagnostics() -> Dictionary:
	var report := super.diagnostics()
	report["signed_in"] = is_signed_in()
	report["anonymous"] = is_anonymous()
	report["project_source"] = project.source if project != null else ""
	# No uid, email or token: the dump is meant to be pasted publicly.
	return report
