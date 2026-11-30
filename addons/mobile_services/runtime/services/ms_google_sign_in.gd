class_name MSGoogleSignIn
extends MSService
## Sign in with Google: the player's Google account, as a token a server can
## trust. Reached as `MobileServices.google`.
##
##     MobileServices.google.signed_in.connect(_on_google)
##     MobileServices.google.sign_in()            # the "Sign in with Google" sheet
##
##     func _on_google(account: Dictionary) -> void:
##         my_server.send({"t": "google_login", "id_token": account["id_token"]})
##
## WHAT THIS IS FOR. A game with online accounts wants to know WHO a player is —
## across reinstalls, across phones, and in a way another player cannot fake.
## The installation id in [MSPlayer] is per install, and a Play Games player id
## is per game. A Google account's id (`sub` in the token) is neither: it is the
## same for that person in every game and on every phone, forever, which is what
## friends lists, matchmaking and "this player was reported" all key on.
##
## NOTHING ON THE DEVICE IS PROOF. The account dictionary's fields are read
## from the token WITHOUT checking its signature; they are for showing "Signed
## in as …" and nothing else. The proof is [code]account["id_token"][/code], a
## JWT signed by Google, which the game sends to its own server once and the
## server verifies (signature against Google's keys, `aud` = the web client id,
## `iss` = accounts.google.com, `exp` in the future). The server then answers
## with its own session token, and the ID token is not needed again.
##
## WHAT IS COLLECTED, and why this is opt-in. Unlike every other service here,
## this one hands the game an email address, a name and a picture — the player
## chose to sign in, and Google shows them exactly what is shared before they
## do. Nothing is written to disk by this class, and nothing is sent anywhere;
## where the token goes is the game's decision. Declare it on the Play Data
## Safety form ("Personal info: email address, name — account management").
##
## ANDROID ONLY for now (Credential Manager). On iOS, desktop and in the editor
## every method answers SERVICE_UNAVAILABLE and the game carries on, the same
## as any service without its native half.

## The account fields, as keys of the dictionary [signal signed_in] carries.
const KEY_ID := "id"                  ## the Google account id (`sub`): permanent, the one to store
const KEY_EMAIL := "email"
const KEY_EMAIL_VERIFIED := "email_verified"
const KEY_NAME := "name"
const KEY_GIVEN_NAME := "given_name"
const KEY_FAMILY_NAME := "family_name"
const KEY_PICTURE := "picture"        ## an https URL, or ""
const KEY_ID_TOKEN := "id_token"      ## the JWT to send to a server; valid about an hour
const KEY_EXPIRES_AT := "expires_at"  ## unix seconds the token expires at

signal signed_in(account: Dictionary)
## `error["silent"]` is true when it was a silent attempt; a silent attempt
## fails with NOT_READY for every player who has not signed in before, which is
## the normal first-launch answer and nothing to show anyone.
signal sign_in_failed(error: Dictionary)
signal signed_out

## Set by [MobileServices], so a sign-in also updates the identity facade.
var player: MSService = null

var _account: Dictionary = {}
var _silent_attempt := false
var _client_known := false


func is_enabled() -> bool:
	return config != null and bool(config.google_sign_in["enabled"])


func setup() -> void:
	if not is_enabled() or not is_available():
		return
	for signal_name in ["google_signed_in", "google_sign_in_failed", "google_signed_out"]:
		native.connect_signal(signal_name, Callable(self, "_on_native_" + signal_name))
	_client_known = bool(native.call_method(
		"configure", [str(config.google_sign_in["web_client_id"]).strip_edges()], false
	))
	if not _client_known:
		log.warn(service_name, (
			"no web client id. Set google_sign_in/web_client_id, or enable Google as a "
			+ "sign-in provider in Firebase and export with the new google-services.json."
		))
	_started = true
	if bool(config.google_sign_in["sign_in_on_start"]):
		sign_in_silently()


## Shows the "Sign in with Google" sheet: every Google account on the phone,
## and the player picks one. Call it from a button the player pressed —
## Google's branding rules and the player's trust both expect that.
##
## Answers on [signal signed_in] or [signal sign_in_failed]; the dictionary
## returned here is only "could the request be made" (`{}` when it was).
##
## `nonce`, when given, is copied into the token's `nonce` claim: a server that
## handed it out can then refuse a token that was captured and replayed.
func sign_in(nonce: String = "") -> Dictionary:
	return _request(true, nonce)


## Signs a returning player in without showing anything, when exactly one
## Google account on the phone has signed in to this game before. Everyone else
## gets [signal sign_in_failed] with NOT_READY and `silent = true` — offer the
## button then.
##
## Also the way to get a FRESH token: ID tokens last about an hour, so a game
## that needs to re-prove identity later calls this rather than reusing an old
## [method get_id_token].
func sign_in_silently(nonce: String = "") -> Dictionary:
	return _request(false, nonce)


func _request(interactive: bool, nonce: String) -> Dictionary:
	var problem := guard("sign in with Google")
	if not problem.is_empty():
		return problem
	if not _started:
		return fail(MSError.NOT_INITIALIZED, "call MobileServices.initialize() first")
	_silent_attempt = not interactive
	native.call_method("signIn", [interactive, nonce])
	return {}


## Forgets the account in this game, and tells Credential Manager not to pick
## it silently next time. The phone's Google account itself stays signed in:
## that is the player's, not the game's.
func sign_out() -> Dictionary:
	var had := not _account.is_empty()
	_account = {}
	if had and player != null and str(player.call("get_provider")) == MSPlayer.PROVIDER_GOOGLE:
		player.call("sign_out")
	var problem := guard("sign out of Google")
	if not problem.is_empty():
		if had:
			signed_out.emit()
		return problem
	native.call_method("signOut")
	return {}


func is_signed_in() -> bool:
	return not _account.is_empty()


## Everything known about the signed-in account, or `{}`. A copy.
func get_account() -> Dictionary:
	return _account.duplicate()


## The permanent Google account id (the token's `sub`). "" when signed out.
## This is the value to key an online account, a friends list or a ban on —
## never the email, which a player can change.
func get_google_id() -> String:
	return str(_account.get(KEY_ID, ""))


func get_email() -> String:
	return str(_account.get(KEY_EMAIL, ""))


func get_display_name() -> String:
	return str(_account.get(KEY_NAME, ""))


func get_photo_url() -> String:
	return str(_account.get(KEY_PICTURE, ""))


## The Google-signed ID token, for a server to verify. "" when signed out.
## Never log it and never store it: it proves the player's identity to anyone
## holding it until it expires.
func get_id_token() -> String:
	return str(_account.get(KEY_ID_TOKEN, ""))


## Whether [method get_id_token] still has at least `margin` seconds left.
func has_fresh_token(margin: int = 60) -> bool:
	if get_id_token().is_empty():
		return false
	return int(_account.get(KEY_EXPIRES_AT, 0)) > int(Time.get_unix_time_from_system()) + margin


# --- Pure helpers, used by the callbacks and by the tests ----------------

## The claims of a JWT, decoded but NOT VERIFIED. For display and routing on
## the device only; a server must check the signature itself.
static func decode_claims(id_token: String) -> Dictionary:
	var parts := id_token.split(".")
	if parts.size() < 2:
		return {}
	var payload := parts[1].replace("-", "+").replace("_", "/")
	while payload.length() % 4 != 0:
		payload += "="
	var bytes := Marshalls.base64_to_raw(payload)
	if bytes.is_empty():
		return {}
	var parsed = JSON.parse_string(bytes.get_string_from_utf8())
	return parsed if parsed is Dictionary else {}


## Turns what the native side sends into the account dictionary, filling
## anything it left out from the token's own claims. `{}` when there is no
## usable account in it.
static func account_from_native(data: Dictionary) -> Dictionary:
	var token := str(data.get(KEY_ID_TOKEN, ""))
	var claims := decode_claims(token)
	var id := str(data.get(KEY_ID, claims.get("sub", "")))
	if id.is_empty() or token.is_empty():
		return {}
	return {
		KEY_ID: id,
		KEY_EMAIL: str(data.get(KEY_EMAIL, claims.get("email", ""))),
		KEY_EMAIL_VERIFIED: bool(data.get(KEY_EMAIL_VERIFIED, claims.get("email_verified", false))),
		KEY_NAME: str(data.get(KEY_NAME, claims.get("name", ""))),
		KEY_GIVEN_NAME: str(data.get(KEY_GIVEN_NAME, claims.get("given_name", ""))),
		KEY_FAMILY_NAME: str(data.get(KEY_FAMILY_NAME, claims.get("family_name", ""))),
		KEY_PICTURE: str(data.get(KEY_PICTURE, claims.get("picture", ""))),
		KEY_ID_TOKEN: token,
		KEY_EXPIRES_AT: int(data.get(KEY_EXPIRES_AT, claims.get("exp", 0))),
	}


static func _translate(code: int) -> String:
	match code:
		1: return MSError.USER_CANCELLED
		2: return MSError.NETWORK_ERROR
		3: return MSError.UNSUPPORTED
		4: return MSError.INVALID_CONFIGURATION
		5: return MSError.NOT_READY
	return MSError.UNKNOWN


# --- Native callbacks ---------------------------------------------------

func _on_native_google_signed_in(account_json: String) -> void:
	var account := account_from_native(parse_object(account_json))
	if account.is_empty():
		_on_native_google_sign_in_failed(9, "the sign-in answer carried no Google account")
		return
	_account = account
	# The account id, not the token: the token is a credential.
	log.info(service_name, "signed in with Google")
	if player != null:
		player.call(
			"adopt_platform_identity", MSPlayer.PROVIDER_GOOGLE,
			str(account[KEY_ID]), str(account[KEY_NAME])
		)
	signed_in.emit(account.duplicate())


func _on_native_google_sign_in_failed(code: int, message: String) -> void:
	var error := MSError.make(_translate(code), message, service_name, code)
	error["silent"] = _silent_attempt
	if code == 5:
		error["message"] = (
			"no Google account has signed in to this game on this phone yet" if _silent_attempt
			else "there is no Google account on this phone"
		)
	# A silent miss and a dismissed sheet are answers, not failures worth
	# keeping for the diagnostics dump.
	if code != 5 and code != 1:
		record(error)
	sign_in_failed.emit(error)


func _on_native_google_signed_out() -> void:
	signed_out.emit()


func diagnostics() -> Dictionary:
	var report := super.diagnostics()
	report["signed_in"] = is_signed_in()
	report["web_client_id_known"] = _client_known
	# No id, no email and no token: the dump is meant to be pasted publicly.
	return report
