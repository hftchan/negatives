package local.lrhost.negatives

import android.app.Application
import local.lrhost.negatives.state.NegativesAppState

class NegativesApplication : Application() {
    lateinit var appState: NegativesAppState
        private set

    override fun onCreate() {
        super.onCreate()
        appState = NegativesAppState(this)
    }
}
