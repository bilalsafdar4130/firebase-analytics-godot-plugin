package com.bilalsafdar.godot.mobileservices.googlesignin

import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.util.Base64
import androidx.credentials.ClearCredentialStateRequest
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.CustomCredential
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetCredentialResponse
import androidx.credentials.exceptions.ClearCredentialException
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.GetCredentialInterruptedException
import androidx.credentials.exceptions.GetCredentialProviderConfigurationException
import androidx.credentials.exceptions.GetCredentialUnsupportedException
import androidx.credentials.exceptions.NoCredentialException
import com.bilalsafdar.godot.mobileservices.core.Json
import com.bilalsafdar.godot.mobileservices.core.MobileServicesPlugin
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GetSignInWithGoogleOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import org.godotengine.godot.Godot
import org.godotengine.godot.plugin.SignalInfo
import org.godotengine.godot.plugin.UsedByGodot
import org.json.JSONObject
import java.util.concurrent.Executor

/**
 * Sign in with Google, through Android's Credential Manager.
 *
 * WHAT THE GAME GETS. A Google ID token: a JWT signed by Google that names the
 * account (`sub`, its permanent Google id), the app it was issued to (`aud`,
 * the WEB client id) and, when the player allows it, an email address, a name
 * and a picture. The token is what a game server verifies; the plain fields
 * are for showing "Signed in as …". Nothing here is trusted on the device.
 *
 * WHY CREDENTIAL MANAGER. `GoogleSignInClient` (play-services-auth) is
 * deprecated and Google removes it from new SDKs; Credential Manager is the
 * replacement Google documents for "Sign in with Google" on Android.
 *
 * TWO WAYS IN, both from [signIn]:
 *
 * - SILENT (`interactive = false`): only accounts that have already signed in
 *   to this app, auto-selected when there is exactly one. What a game calls at
 *   start-up so a returning player is signed in without a tap. Fails with
 *   [CODE_NO_ACCOUNT] for everyone else, which is not an error to show.
 * - INTERACTIVE (`interactive = true`): the "Sign in with Google" sheet, every
 *   Google account on the device, behind an explicit button the player pressed.
 *
 * THE WEB CLIENT ID. Credential Manager issues the token to a server, so it
 * needs the WEB OAuth client id of the project (not the Android one). The game
 * may pass it; if it does not, the `default_web_client_id` string resource is
 * used — the export plugin writes that from google-services.json, the same way
 * Google's own Gradle plugin does.
 */
class MobileServicesGoogleSignInPlugin(godot: Godot) : MobileServicesPlugin(godot) {

	companion object {
		const val PLUGIN_NAME = "MobileServicesGoogleSignIn"

		/** Matches `MSGoogleSignIn._translate` on the GDScript side. */
		private const val CODE_CANCELLED = 1
		private const val CODE_INTERRUPTED = 2
		private const val CODE_UNSUPPORTED = 3
		private const val CODE_NOT_CONFIGURED = 4
		private const val CODE_NO_ACCOUNT = 5
		private const val CODE_UNKNOWN = 9
	}

	override fun getPluginName(): String = PLUGIN_NAME

	override fun getPluginSignals(): MutableSet<SignalInfo> = mutableSetOf(
		SignalInfo("google_signed_in", String::class.java),
		SignalInfo("google_sign_in_failed", Int::class.javaObjectType, String::class.java),
		SignalInfo("google_signed_out")
	)

	private var webClientId: String = ""
	private var busy = false
	private var cancel: CancellationSignal? = null

	/** Callbacks back on the UI thread, without pulling in androidx.core for
	 * ContextCompat.getMainExecutor (Activity.getMainExecutor is API 28+). */
	private val mainExecutor = Executor { Handler(Looper.getMainLooper()).post(it) }

	@UsedByGodot
	fun lastError(): String = lastFailure

	/** `clientId` may be empty: the generated `default_web_client_id`
	 * resource is used then. Answers whether a client id is now known. */
	@UsedByGodot
	fun configure(clientId: String): Boolean = safelyReturn("configure", false) {
		webClientId = clientId.trim().ifEmpty { resourceClientId() }
		if (webClientId.isEmpty()) {
			logWarn(
				"no web client id: set google_sign_in/web_client_id in mobile_services.cfg, " +
					"or put a google-services.json with an OAuth web client in the build"
			)
		}
		webClientId.isNotEmpty()
	}

	@UsedByGodot
	fun isBusy(): Boolean = busy

	/**
	 * Asks Credential Manager for a Google ID token.
	 *
	 * `nonce` is passed through into the token's `nonce` claim when not empty,
	 * so a server that issued it can refuse a replayed token.
	 */
	@UsedByGodot
	fun signIn(interactive: Boolean, nonce: String) = onUi("signIn") {
		val activity = getActivity() ?: return@onUi
		if (webClientId.isEmpty()) {
			webClientId = resourceClientId()
		}
		if (webClientId.isEmpty()) {
			signal(
				"google_sign_in_failed", CODE_NOT_CONFIGURED,
				"Google sign-in has no web client id (google_sign_in/web_client_id)"
			)
			return@onUi
		}
		if (busy) {
			// A second sheet on top of the first is not something Credential
			// Manager handles gracefully; the first answer serves both callers.
			return@onUi
		}
		busy = true
		val request = GetCredentialRequest.Builder()
			.addCredentialOption(
				if (interactive) {
					GetSignInWithGoogleOption.Builder(webClientId)
						.apply { if (nonce.isNotEmpty()) setNonce(nonce) }
						.build()
				} else {
					GetGoogleIdOption.Builder()
						.setServerClientId(webClientId)
						.setFilterByAuthorizedAccounts(true)
						.setAutoSelectEnabled(true)
						.apply { if (nonce.isNotEmpty()) setNonce(nonce) }
						.build()
				}
			)
			.build()
		val cancellation = CancellationSignal()
		cancel = cancellation
		CredentialManager.create(activity).getCredentialAsync(
			activity, request, cancellation, mainExecutor,
			object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
				override fun onResult(result: GetCredentialResponse) {
					busy = false
					safely("signIn/result") { deliver(result) }
				}

				override fun onError(e: GetCredentialException) {
					busy = false
					safely("signIn/error") {
						val code = classify(e)
						if (code != CODE_NO_ACCOUNT && code != CODE_CANCELLED) {
							recordFailure("signIn", e)
						}
						signal(
							"google_sign_in_failed", code,
							e.errorMessage?.toString() ?: e.type
						)
					}
				}
			}
		)
	}

	/** Gives up on a sheet that is still open, if there is one. */
	@UsedByGodot
	fun cancelSignIn() = safely("cancelSignIn") {
		cancel?.cancel()
		cancel = null
		busy = false
	}

	/**
	 * Clears Credential Manager's state for this app, so the next SILENT sign-in
	 * does not pick the same account by itself. The Google account itself stays
	 * signed in on the phone: that belongs to the player, not to a game.
	 */
	@UsedByGodot
	fun signOut() = onUi("signOut") {
		val activity = getActivity() ?: return@onUi
		CredentialManager.create(activity).clearCredentialStateAsync(
			ClearCredentialStateRequest(), CancellationSignal(), mainExecutor,
			object : CredentialManagerCallback<Void?, ClearCredentialException> {
				override fun onResult(result: Void?) {
					signal("google_signed_out")
				}

				override fun onError(e: ClearCredentialException) {
					recordFailure("signOut", e)
					// Forgetting locally still happened on the GDScript side.
					signal("google_signed_out")
				}
			}
		)
	}

	private fun deliver(result: GetCredentialResponse) {
		val credential = result.credential
		if (credential !is CustomCredential ||
			credential.type != GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL
		) {
			signal(
				"google_sign_in_failed", CODE_UNKNOWN,
				"Credential Manager answered with a ${credential.type} credential, not a Google ID token"
			)
			return
		}
		val google = GoogleIdTokenCredential.createFrom(credential.data)
		val claims = claimsOf(google.idToken)
		val sub = claims.optString("sub", "")
		if (sub.isEmpty()) {
			signal("google_sign_in_failed", CODE_UNKNOWN, "the Google ID token has no subject")
			return
		}
		clearFailure()
		logInfo("signed in with Google")
		signal(
			"google_signed_in",
			Json.string(
				"id" to sub,
				// GoogleIdTokenCredential.id is the account's EMAIL, not its id —
				// the permanent id is only in the token's `sub` claim.
				"email" to (claims.optString("email", "").ifEmpty { google.id }),
				"email_verified" to claims.optBoolean("email_verified", false),
				"name" to (google.displayName ?: claims.optString("name", "")),
				"given_name" to (google.givenName ?: ""),
				"family_name" to (google.familyName ?: ""),
				"picture" to (google.profilePictureUri?.toString() ?: claims.optString("picture", "")),
				"id_token" to google.idToken,
				"expires_at" to claims.optLong("exp", 0L)
			)
		)
	}

	/** The token's payload, UNVERIFIED — for display and routing only. The
	 * server is what checks the signature. */
	private fun claimsOf(token: String): JSONObject {
		val parts = token.split(".")
		if (parts.size < 2) return JSONObject()
		return try {
			val bytes = Base64.decode(parts[1], Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
			JSONObject(String(bytes, Charsets.UTF_8))
		} catch (error: Throwable) {
			JSONObject()
		}
	}

	private fun resourceClientId(): String {
		val activity = getActivity() ?: return ""
		val id = activity.resources.getIdentifier("default_web_client_id", "string", activity.packageName)
		return if (id != 0) activity.getString(id).trim() else ""
	}

	private fun classify(error: GetCredentialException): Int = when (error) {
		is GetCredentialCancellationException -> CODE_CANCELLED
		is GetCredentialInterruptedException -> CODE_INTERRUPTED
		is NoCredentialException -> CODE_NO_ACCOUNT
		is GetCredentialUnsupportedException -> CODE_UNSUPPORTED
		is GetCredentialProviderConfigurationException -> CODE_NOT_CONFIGURED
		else -> CODE_UNKNOWN
	}
}
