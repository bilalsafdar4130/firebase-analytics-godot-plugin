# Firebase Authentication and Cloud Firestore

`MobileServices.auth` (`MSFirebaseAuth`) and `MobileServices.firestore`
(`MSFirestore`) give a game player accounts and cloud saves.

## Why REST and not the Firebase Android SDK

Both talk to Firebase's public REST APIs (`identitytoolkit`, `securetoken`,
`firestore.googleapis.com`) from GDScript:

- **No native module and nothing added to the APK.** The Firestore Android SDK
  brings gRPC and protobuf (several MB) and starts work at app launch; on a
  low-end phone that is start-up time and memory the game pays every launch.
- **Works in the editor and on desktop**, so the whole flow can be tested
  headlessly (`tests/test_firebase_auth.gd`, `tests/test_firestore.gd`) and
  against the Firebase emulators.
- **Same security model**: every request carries the player's Firebase ID token
  and the Firestore security rules decide what it may do.

What it does not have is the SDK's offline cache. It is designed for
**local-first** games: the game's own save is the truth on the device, and
Firestore is where that save is backed up and merged between phones.

Sign in with Google itself still comes from `MobileServices.google`
(Credential Manager, `googlesignin` module): its Google ID token is exchanged
for a Firebase session with `signInWithIdp`, exactly what
`GoogleAuthProvider.getCredential(idToken, null)` does in the native SDK.

## Setting it up

1. Firebase console → Authentication → Sign-in method: enable **Google** (and
   **Anonymous** for guest play).
2. Firebase → Project settings → your Android app → add the **SHA-1 and
   SHA-256** of the debug key, the upload key and the **Play App Signing** key.
   Download `google-services.json` again: it must list an `oauth_client` with
   `client_type: 3` (web) and one with `client_type: 1` (Android, with
   `certificate_hash`).
3. Put `google-services.json` in `android/build/` before an export (CI copies
   it there). The export plugin writes the project id and API key into the
   package as `res://firebase_client.cfg`.
4. `mobile_services.cfg`:

   ```ini
   [google_sign_in]
   enabled = true

   [firebase_auth]
   enabled = true
   google_services_path = "res://google-services.json"   ; editor / desktop only

   [firestore]
   enabled = true
   ```

5. Call `MobileServices.start_accounts()` at launch (it sends nothing), or
   `MobileServices.initialize()`.
6. Publish security rules (below). Never leave Firestore in test mode.

## Auth

Every async method answers a Dictionary: `{"ok": true, "user": {...}}`, or an
`MSError` dictionary with `"ok": false`. Use them with `await`.

| Method | |
|---|---|
| `is_signed_in()`, `get_uid()`, `get_user()`, `is_anonymous()`, `has_provider("google.com")` | immediate, offline |
| `await sign_in_anonymously()` | "Play as guest" |
| `await sign_in_with_google(google_id_token)` | sign in (or create) the Google user |
| `await link_with_google(google_id_token)` | add Google to a guest, keeping the uid |
| `await update_display_name(name)` | the Firebase profile name |
| `await delete_account()` | delete the Firebase user (delete its data first) |
| `sign_out()` | forget the session on this device |
| `await get_id_token(force)` | for your own REST calls |
| signal `user_changed(user)` | `{}` = signed out |

**The session is kept** encrypted in `user://mobile_services_auth.cfg`, so a
returning player is signed in at launch with no network. Tokens are refreshed
only when a request needs one.

**Error codes the game should handle**

| Code | Meaning | What to do |
|---|---|---|
| `NETWORK_ERROR` | offline, timeout, 5xx | keep playing locally, retry later |
| `CREDENTIAL_IN_USE` | the Google account already belongs to another Firebase user | ask the player whose progress to keep; never decide silently |
| `REQUIRES_RECENT_LOGIN` | deletion needs a fresh sign-in | sign in with Google again, retry |
| `ACCOUNT_GONE` | deleted or disabled elsewhere; the device was signed out | show the sign-in choice again |
| `INVALID_CONFIGURATION` | provider not enabled, bad API key, no project | fix the console / config |

## Firestore

```gdscript
var doc := await MobileServices.firestore.get_document("users/" + uid)
# {"ok": true, "exists": bool, "data": {...}, "update_time": "..."}

await MobileServices.firestore.commit([{
    "path": "users/" + uid,
    "set": {"displayName": "BOLT", "stats": {"wins": 3}},   # merged leaf by leaf
    "mask": ["displayName", "stats"],                      # optional: replace these whole
    "transforms": [{"field": "lastLoginAt", "op": "server_time"}],
    "exists": true,                                        # optional precondition
}])

# A transaction: writes apply only if what was read did not change.
var tx := await MobileServices.firestore.begin_transaction()
var doc := await MobileServices.firestore.get_document(path, tx["transaction"])
var result := await MobileServices.firestore.commit(writes, tx["transaction"])
# result["code"] == NETWORK_ERROR and result["status"] == "ABORTED": read again and retry
```

Transform ops: `server_time`, `increment`, `maximum`, `minimum`, `union`
(appendMissingElements), `remove` (removeAllFromArray).

Write at checkpoints (sign-in, end of a match, a purchase, app pause), not per
frame: about one write a second per document is Firestore's sustained limit.

## Security rules

Rules decide everything; the API key authorises nothing. Start from:

```
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    match /users/{uid} {
      allow read, delete: if request.auth != null && request.auth.uid == uid;
      allow create, update: if request.auth != null && request.auth.uid == uid
        && /* validate every field: types, ranges, sizes, createdAt unchanged */ true;
    }
  }
}
```

Anything written by the client can be faked by a modified client (coins,
wins, trophies). Rules can bound it; only a server (Cloud Functions) can
verify it.

## Testing against the emulators

```bash
firebase emulators:start --only auth,firestore --project demo-test
```

```ini
[firebase_auth]
emulator_host = "127.0.0.1:9099"
[firestore]
emulator_host = "127.0.0.1:8080"
```

Never ship with `emulator_host` set; the config warns in a production build.
