# Sign in with Google

`MobileServices.google` (`MSGoogleSignIn`) signs the player in with their
**Google account** through Android's Credential Manager and gives the game a
**Google-signed ID token**. A game server verifies that token and from then on
knows who the player is by their **Google account id** — the token's `sub`
claim, which is the same for that person in every game, on every phone, forever.

That id is what online features key on: accounts that survive a reinstall or a
new phone, friends found by their Google address, random matches between
verified players, and (later) marking or banning a player.

Android only today. On iOS, desktop and in the editor every method answers
`SERVICE_UNAVAILABLE` and the game carries on.

## It is not Play Games

| | Play Games (`player` / `play_games`) | Google Sign-In (`google`) |
|---|---|---|
| Identifies | a player *in one game* | the *Google account* |
| Same id in another game | no | yes |
| Gives the game | a player id, a gamer name | id, email, name, picture, an ID token |
| A server verifies it with | a one-time auth code + the client **secret** | the ID token alone, against Google's public keys |

They can both be on; neither needs the other.

## Setting it up (once per game)

1. **Firebase console → Authentication → Sign-in method → enable Google.**
   This creates the project's OAuth **web client**. Download
   `google-services.json` again afterwards: it now lists that client
   (`oauth_client` with `client_type: 3`), and the export plugin writes it into
   the build as `default_web_client_id`, so `web_client_id` can stay empty.
2. **Register every SHA-1 the app is signed with** in Firebase → Project
   settings → your Android app → *Add fingerprint*: the **upload key**, the
   **Play App Signing key** (Play Console → Test and release → App integrity),
   and the debug key for debug builds. Without the right fingerprint every
   sign-in fails with a "developer console is not set up correctly" error —
   Google checks the signature of the APK that asks.
3. `mobile_services.cfg`:
   ```ini
   [google_sign_in]
   enabled = true
   web_client_id = ""        ; or the "....apps.googleusercontent.com" web client id
   sign_in_on_start = false
   ```
4. Rebuild the Android plugins (`tools/build_android.sh`) — this adds
   `mobile-services-googlesignin-*.aar` — and export. The export plugin adds
   `androidx.credentials`, its Play services provider and Google's `googleid`
   library to the app.
5. Play Console → App content → **Data safety**: declare *Personal info →
   Email address, Name*, collected, for *Account management*.

The web client id is public (it is in every APK). The client **secret** is not
needed for ID tokens at all — never put one in a game.

## Using it

```gdscript
func _ready() -> void:
    MobileServices.google.signed_in.connect(_on_google)
    MobileServices.google.sign_in_failed.connect(_on_google_failed)

func _on_sign_in_with_google_pressed() -> void:
    MobileServices.google.sign_in()               # the sheet with every account

func _on_google(account: Dictionary) -> void:
    print("Signed in as ", account["email"])
    my_server.send({"t": "google_login", "id_token": account["id_token"]})

func _on_google_failed(error: Dictionary) -> void:
    if error["code"] == MSError.USER_CANCELLED or error.get("silent", false):
        return                                     # not something to show
    show_message("Google sign-in failed: " + error["message"])
```

`sign_in_silently()` signs a returning player in with no sheet when exactly one
account on the phone has used this game before; everyone else gets
`sign_in_failed` with `NOT_READY` and `silent = true`. It is also how to get a
**fresh** token — ID tokens expire after about an hour (`has_fresh_token()`).

### The account dictionary

| Key | |
|---|---|
| `id` | The Google account id (`sub`). **The one to store.** Never the email: a player can change it. |
| `email`, `email_verified` | |
| `name`, `given_name`, `family_name` | |
| `picture` | An https URL, or `""`. |
| `id_token` | The JWT for the server. Never log it, never store it. |
| `expires_at` | Unix seconds. |

These fields are read from the token **without** checking its signature. They
are for display. Trust only what the server verified.

## Verifying the token on a server

Check, in this order: the RS256 signature against Google's keys
(`https://www.googleapis.com/oauth2/v3/certs`, cached as their `Cache-Control`
says), `iss` is `accounts.google.com` or `https://accounts.google.com`, `aud` is
**your web client id**, `exp` is in the future, and — if you passed one — the
`nonce` is the one you issued. Then key the account on `sub`. The arcade server
(`bilalsafdar4130/server`, `arcade/google_auth.py`) does exactly this.

## Errors

| Code | When |
|---|---|
| `USER_CANCELLED` | The player closed the sheet. |
| `NOT_READY` | No account to sign in with (silent: none has used this game yet). |
| `INVALID_CONFIGURATION` | No web client id, or Credential Manager is not set up on the device. |
| `NETWORK_ERROR` | Interrupted; try again. |
| `UNSUPPORTED` | This device's Credential Manager cannot do it (no Play services). |
| `UNKNOWN` | Anything else — very often a **missing SHA-1** (step 2); the message says. |
