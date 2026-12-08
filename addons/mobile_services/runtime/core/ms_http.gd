class_name MSHttp
extends Node
## One HTTPS request, awaited. What the REST-based services (Firebase Auth,
## Firestore) are built on.
##
##     var reply := await http.send(HTTPClient.METHOD_POST, url, headers, body)
##     if reply["ok"]: ...
##
## A fresh HTTPRequest per call, freed when it answers: requests run side by
## side, and nothing is left polling between them. HTTPRequest is
## non-blocking, so a slow network never costs a frame.
##
## THE FAKE. Tests set [member fake] to a Callable taking (method, url,
## headers, body) and returning `{"status": int, "body": Variant}`; no request
## is made then. That is how the service logic is tested headlessly, without a
## network and without a Firebase project.

## The answer to every [method send]:
## `ok` (2xx), `status` (HTTP status, 0 when nothing came back),
## `network` (true when the request never got an answer: offline, DNS,
## timeout), `data` (the JSON object, or {}), `text` (the raw body).
var fake: Callable = Callable()

## Seconds before a request is abandoned and reported as a network failure.
var timeout_seconds := 15.0


func send(
	method: int, url: String, headers: PackedStringArray = PackedStringArray(),
	body: String = ""
) -> Dictionary:
	if fake.is_valid():
		var answer: Dictionary = fake.call(method, url, headers, body)
		var status := int(answer.get("status", 0))
		var payload: Variant = answer.get("body", {})
		var text := payload if payload is String else JSON.stringify(payload)
		return _reply(HTTPRequest.RESULT_SUCCESS if status != 0 else HTTPRequest.RESULT_CANT_CONNECT, status, text)

	var request := HTTPRequest.new()
	request.timeout = timeout_seconds
	request.accept_gzip = true
	add_child(request)
	var err := request.request(url, headers, method, body)
	if err != OK:
		request.queue_free()
		return _reply(HTTPRequest.RESULT_CANT_CONNECT, 0, "")
	var result: Array = await request.request_completed
	request.queue_free()
	var bytes: PackedByteArray = result[3]
	return _reply(int(result[0]), int(result[1]), bytes.get_string_from_utf8())


static func _reply(result: int, status: int, text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text) if not text.strip_edges().is_empty() else null
	var reached := result == HTTPRequest.RESULT_SUCCESS and status != 0
	return {
		"ok": reached and status >= 200 and status < 300,
		"status": status if reached else 0,
		"network": not reached,
		"data": parsed if parsed is Dictionary else {},
		"list": parsed if parsed is Array else [],
		"text": text,
	}


## `a=1&b=2`, with every value percent-encoded.
static func form(values: Dictionary) -> String:
	var parts := PackedStringArray()
	for key in values:
		parts.append("%s=%s" % [str(key).uri_encode(), str(values[key]).uri_encode()])
	return "&".join(parts)
