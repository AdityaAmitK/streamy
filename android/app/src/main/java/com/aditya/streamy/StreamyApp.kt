package com.aditya.streamy

import android.app.Application
import com.aditya.streamy.data.StreamyWorkspace

class StreamyApp : Application() {
    lateinit var workspace: StreamyWorkspace
        private set

    override fun onCreate() {
        super.onCreate()
        workspace = StreamyWorkspace(this)
    }
}
