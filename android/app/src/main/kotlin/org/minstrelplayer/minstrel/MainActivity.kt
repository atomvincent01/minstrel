package org.minstrelplayer.minstrel

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioServiceActivity
import java.io.File
import java.lang.ref.WeakReference

/** The app screen; it runs on the engine MinstrelApplication started. */
class MainActivity : AudioServiceActivity() {
    override fun onResume() {
        super.onResume()
        resumed = WeakReference(this)
    }

    override fun onPause() {
        if (resumed?.get() === this) resumed = null
        super.onPause()
    }

    companion object {
        // The shared engine can outlive the phone screen or run solely for Android Auto.
        private var resumed: WeakReference<MainActivity>? = null

        /** Let Android use the preferred player or ask the user to choose one. */
        fun openVideo(url: String?, path: String?, mimeType: String?): Boolean {
            val activity = resumed?.get()?.takeIf { it.hasWindowFocus() } ?: return false
            if (mimeType?.startsWith("video/") != true) return false
            val intent = Intent(Intent.ACTION_VIEW)
            return try {
                val uri = when {
                    url != null && path == null -> {
                        val source = Uri.parse(url)
                        if ((source.scheme != "http" && source.scheme != "https") ||
                            source.host.isNullOrEmpty() || source.userInfo != null
                        ) return false
                        source
                    }
                    path != null && url == null -> {
                        val file = File(path)
                        if (!file.isFile) return false
                        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        FileProvider.getUriForFile(activity, "${activity.packageName}.video", file)
                    }
                    else -> return false
                }
                activity.startActivity(intent.setDataAndType(uri, mimeType))
                true
            } catch (_: ActivityNotFoundException) {
                false
            } catch (_: SecurityException) {
                false
            } catch (_: IllegalArgumentException) {
                false
            }
        }
    }
}
