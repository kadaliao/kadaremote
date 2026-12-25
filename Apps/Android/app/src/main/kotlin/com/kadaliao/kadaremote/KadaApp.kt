package com.kadaliao.kadaremote

import android.app.Application

class KadaApp : Application() {
    /** Fails when the key of this device cannot be read. */
    val model: Result<AppModel> by lazy { runCatching { AppModel(this) } }
}
