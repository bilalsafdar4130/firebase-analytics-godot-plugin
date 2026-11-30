// Sign in with Google, through Android's Credential Manager.
//
// Not Play Games: this is the player's GOOGLE ACCOUNT, and what it hands back is
// a Google-signed ID token a game server can verify for itself. Its `sub` claim
// is the account's permanent Google id, the one to key an online account on.
// See docs/google_sign_in.md.
//
// Android only. There is no iOS module yet; on iOS the GDScript service answers
// SERVICE_UNAVAILABLE like every other service without a native half.
plugins {
	id("com.android.library")
	id("org.jetbrains.kotlin.android")
}

android {
	namespace = "com.bilalsafdar.godot.mobileservices.googlesignin"
	defaultConfig {
		manifestPlaceholders["godotPluginName"] = "MobileServicesGoogleSignIn"
		manifestPlaceholders["godotPluginClass"] =
			"com.bilalsafdar.godot.mobileservices.googlesignin.MobileServicesGoogleSignInPlugin"
	}
}

dependencies {
	compileOnly(project(":core"))
	// The same versions the export plugin adds to the app (DEPENDENCIES in
	// editor/android_export_plugin.gd). Bump them together.
	compileOnly("androidx.credentials:credentials:1.3.0")
	compileOnly("com.google.android.libraries.identity.googleid:googleid:1.1.1")
}
