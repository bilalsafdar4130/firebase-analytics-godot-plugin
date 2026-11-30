extends RefCounted
## Sign in with Google: the parts that do not need a phone.
##
## The token decoding, the account dictionary, the configuration, which module
## an export ships and where the web client id comes from. A mistake in any of
## them is a build where the Google button does nothing — or, worse, sends a
## server an account id that is not the account's.

const AndroidExport := preload("res://addons/mobile_services/editor/android_export_plugin.gd")
const Editor := preload("res://addons/mobile_services/editor/editor_config.gd")

const WEB_CLIENT := "123456789012-abcdef.apps.googleusercontent.com"


func run() -> Array[MSTestCase]:
	return [
		_claims_are_decoded(),
		_account_is_built_from_the_token(),
		_config_is_read_and_checked(),
		_module_ships_on_android_only(),
		_web_client_id_comes_from_google_services(),
		_service_refuses_without_its_plugin(),
	]


## A JWT with the given claims and a junk signature, base64url without padding
## the way Google writes them.
static func _token(claims: Dictionary) -> String:
	var header := Marshalls.utf8_to_base64('{"alg":"RS256","typ":"JWT"}')
	var body := Marshalls.utf8_to_base64(JSON.stringify(claims))
	return "%s.%s.c2ln" % [_url(header), _url(body)]


static func _url(b64: String) -> String:
	return b64.replace("+", "-").replace("/", "_").replace("=", "")


func _claims_are_decoded() -> MSTestCase:
	var test := MSTestCase.new("a Google ID token's claims are decoded")
	# A name with characters that turn into '-' and '_' in base64url, and a
	# length that needs padding put back.
	var claims := {"sub": "109876543210987654321", "email": "racer@example.com", "name": "Zoë ~~>>??", "exp": 2000000000}
	var decoded := MSGoogleSignIn.decode_claims(_token(claims))
	test.equals(str(decoded.get("sub", "")), "109876543210987654321", "the subject")
	test.equals(str(decoded.get("name", "")), "Zoë ~~>>??", "a name that is not plain ASCII")
	test.equals(int(decoded.get("exp", 0)), 2000000000, "the expiry")
	test.equals(MSGoogleSignIn.decode_claims("not a token"), {}, "garbage decodes to nothing")
	test.equals(MSGoogleSignIn.decode_claims(""), {}, "nothing decodes to nothing")
	return test


func _account_is_built_from_the_token() -> MSTestCase:
	var test := MSTestCase.new("the account dictionary is complete, and keyed on sub")
	var token := _token({"sub": "1111", "email": "a@example.com", "email_verified": true, "name": "A B", "exp": 1900000000})
	# What the native half sends: its own fields win, the token fills the rest.
	var account := MSGoogleSignIn.account_from_native({"id_token": token, "name": "Shown Name"})
	test.equals(account.get("id"), "1111", "the id is the token's sub, not the email")
	test.equals(account.get("email"), "a@example.com", "email from the token")
	test.equals(account.get("email_verified"), true, "email_verified from the token")
	test.equals(account.get("name"), "Shown Name", "the native display name wins")
	test.equals(account.get("expires_at"), 1900000000, "expiry")
	test.equals(account.get("id_token"), token, "the token itself is kept for the server")
	test.equals(MSGoogleSignIn.account_from_native({"id": "1111"}), {}, "no token, no account")
	test.equals(MSGoogleSignIn.account_from_native({"id_token": _token({"email": "x@y"})}), {}, "no subject, no account")
	return test


func _config_is_read_and_checked() -> MSTestCase:
	var test := MSTestCase.new("[google_sign_in] is read and checked")
	var off := MSConfig.from_dictionary({})
	test.equals(off.google_sign_in["enabled"], false, "off unless a game turns it on")
	var on := MSConfig.from_dictionary({
		"google_sign_in": {"enabled": true, "web_client_id": WEB_CLIENT, "sign_in_on_start": true},
	})
	test.is_empty_array(on.errors, "a good section has no errors")
	test.equals(on.google_sign_in["web_client_id"], WEB_CLIENT, "web client id")
	test.equals(on.google_sign_in["sign_in_on_start"], true, "sign_in_on_start")
	test.equals(on.summary()["google_sign_in"], true, "the summary says so")
	var bad := MSConfig.from_dictionary({
		"google_sign_in": {"enabled": true, "web_client_id": "com.example.game"},
	})
	test.contains(bad.errors, "web_client_id", "a package name is not a client id")
	var nothing := MSConfig.from_dictionary({
		"analytics": {"enabled": false, "crashlytics_enabled": false},
		"google_sign_in": {"enabled": true},
	})
	test.contains(nothing.warnings, "google_sign_in", "no id and no google-services.json warns")
	var unknown := MSConfig.from_dictionary({"google_sign_in": {"client": "x"}})
	test.contains(unknown.warnings, "client", "an unknown key warns")
	return test


func _module_ships_on_android_only() -> MSTestCase:
	var test := MSTestCase.new("the googlesignin module ships on Android only")
	var on := MSConfig.from_dictionary({"google_sign_in": {"enabled": true, "web_client_id": WEB_CLIENT}})
	test.check(Editor.required_modules(on, "android").has("googlesignin"), "Android carries it")
	test.check(not Editor.required_modules(on, "ios").has("googlesignin"), "iOS has no such plugin")
	var off := MSConfig.from_dictionary({})
	test.check(not Editor.required_modules(off).has("googlesignin"), "off ships nothing")
	return test


func _web_client_id_comes_from_google_services() -> MSTestCase:
	var test := MSTestCase.new("the web client id is read from google-services.json")
	var client := {
		"client_info": {
			"mobilesdk_app_id": "1:123:android:bbb",
			"android_client_info": {"package_name": "com.example.game"},
		},
		"api_key": [{"current_key": "KEY"}],
		"oauth_client": [
			# The Android client comes first in real files; it is not the one.
			{"client_id": "123-android.apps.googleusercontent.com", "client_type": 1},
			{"client_id": WEB_CLIENT, "client_type": 3},
		],
	}
	test.equals(AndroidExport.web_client_id(client), WEB_CLIENT, "client_type 3 from oauth_client")
	var in_services := {
		"oauth_client": [],
		"services": {"appinvite_service": {"other_platform_oauth_client": [
			{"client_id": WEB_CLIENT, "client_type": 3},
		]}},
	}
	test.equals(AndroidExport.web_client_id(in_services), WEB_CLIENT, "or from other_platform_oauth_client")
	test.equals(AndroidExport.web_client_id({"oauth_client": []}), "", "none when there is none")
	var config := {"project_info": {"project_number": "123"}, "client": [client]}
	var result := AndroidExport.firebase_resources(config, "com.example.game")
	test.equals(result["values"].get("default_web_client_id", ""), WEB_CLIENT, "written under Google's resource name")
	return test


func _service_refuses_without_its_plugin() -> MSTestCase:
	var test := MSTestCase.new("without its native half, Google sign-in refuses politely")
	var service := MSGoogleSignIn.new()
	service.config = MSConfig.from_dictionary({"google_sign_in": {"enabled": true, "web_client_id": WEB_CLIENT}})
	service.native = MSNative.new("MobileServicesGoogleSignIn_absent")
	service.log = MSLog.new()
	service.service_name = "google_sign_in"
	service.setup()
	var answer := service.sign_in()
	test.equals(str(answer.get("code", "")), MSError.SERVICE_UNAVAILABLE, "sign_in answers unavailable")
	test.check(not service.is_signed_in(), "nobody is signed in")
	test.equals(service.get_google_id(), "", "no id")
	test.check(not service.has_fresh_token(), "no token")
	service.free()
	var disabled := MSGoogleSignIn.new()
	disabled.config = MSConfig.from_dictionary({})
	disabled.native = MSNative.new("MobileServicesGoogleSignIn_absent")
	disabled.log = MSLog.new()
	test.equals(str(disabled.sign_in().get("code", "")), MSError.SERVICE_DISABLED, "switched off answers disabled")
	disabled.free()
	return test
