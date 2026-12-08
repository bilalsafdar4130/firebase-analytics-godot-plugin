class_name MSFirebaseProject
extends RefCounted
## Which Firebase project the REST services talk to: its project id and Web API
## key. Both are PUBLIC identifiers (they are in every APK); they authorise
## nothing on their own -- Firebase Auth and the Firestore security rules do.
##
## Where they come from, first match wins:
## 1. `res://firebase_client.cfg`, generated into an exported Android build by
##    the export plugin from google-services.json (never committed).
## 2. `firebase_auth/google_services_path` in mobile_services.cfg: a
##    google-services.json read directly. This is what the editor and desktop
##    runs use.

const CLIENT_CONFIG_PATH := "res://firebase_client.cfg"

var project_id := ""
var api_key := ""
## Where the values were read from, for diagnostics ("" = nowhere).
var source := ""


func is_valid() -> bool:
	return not project_id.is_empty() and not api_key.is_empty()


static func load_for(config: MSConfig) -> MSFirebaseProject:
	var project := MSFirebaseProject.new()
	if FileAccess.file_exists(CLIENT_CONFIG_PATH):
		var file := ConfigFile.new()
		if file.load(CLIENT_CONFIG_PATH) == OK:
			project.project_id = str(file.get_value("firebase", "project_id", ""))
			project.api_key = str(file.get_value("firebase", "google_api_key", ""))
			project.source = CLIENT_CONFIG_PATH
			if project.is_valid():
				return project
	var path := str(config.firebase_auth["google_services_path"]).strip_edges() if config != null else ""
	if not path.is_empty() and FileAccess.file_exists(path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if parsed is Dictionary:
			var found := from_google_services(parsed, str(config.firebase_auth["android_package"]))
			project.project_id = found["project_id"]
			project.api_key = found["api_key"]
			project.source = path
	return project


## Project id and API key out of a parsed google-services.json. `package_name`
## picks the client block; "" takes the first. Pure, for the tests.
static func from_google_services(config: Dictionary, package_name: String) -> Dictionary:
	var project_info: Dictionary = config.get("project_info", {})
	var key := ""
	for entry in config.get("client", []):
		if not (entry is Dictionary):
			continue
		var info: Dictionary = entry.get("client_info", {})
		var android: Dictionary = info.get("android_client_info", {})
		if not package_name.is_empty() and str(android.get("package_name", "")) != package_name:
			continue
		for k in entry.get("api_key", []):
			if k is Dictionary and not str(k.get("current_key", "")).is_empty():
				key = str(k["current_key"])
				break
		if not key.is_empty():
			break
	return {"project_id": str(project_info.get("project_id", "")), "api_key": key}
