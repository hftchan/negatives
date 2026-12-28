package local.lrhost.negatives.engine

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.PerformanceHintManager
import android.os.PowerManager
import android.os.Process
import kotlin.math.max
import kotlin.math.min

/**
 * Hardware-aware resource scheduler tailored for Google Pixel 6 Pro (12 GB LPDDR5 RAM, Tensor GS101
 * 2xX1 + 2xA76 + 4xA55, 20-core Mali-G78 MP20, 120 Hz LTPO OLED, Android 17 16 KB page support)
 * while scaling smoothly across every Android 12–17 phone and tablet.
 */
class HardwareProfile(private val context: Context) {
    enum class Tier(val label: String) {
        PIXEL_PRO_HIGH_RAM("High-RAM Pro (12 GB+)"),
        STANDARD("Standard (6–10 GB)"),
        COMPACT("Compact (<6 GB)")
    }

    val totalRamBytes: Long
    val totalRamGB: Double
    val cpuCores: Int = Runtime.getRuntime().availableProcessors().coerceAtLeast(2)
    val socModel: String = if (Build.VERSION.SDK_INT >= 31) Build.SOC_MODEL.ifBlank { Build.HARDWARE } else Build.HARDWARE
    val deviceModel: String = "${Build.MANUFACTURER} ${Build.MODEL}".trim()
    val pageSizeBytes: Int = if (NativeBridge.loaded) NativeBridge.nativePageSize() else 4096
    val tier: Tier

    // Tuned memory & parallelism budgets (leveraging off-heap C++ buffers beyond JVM heap limits!)
    val workingPhotos: Int
    val decodedRaws: Int
    val previewCacheBytes: Long
    val neighborPrefetchRadius: Int
    val rawWorkers: Int
    val magickLanes: Int
    val maxFullExportLanes: Int
    /** Threads per native C job (nr_cores): avoids 32-thread contention across 4xA55 efficiency cores on Tensor GS101. */
    val nativeThreads: Int

    @Volatile var gpuRenderer: String = "OpenGL ES 3.2"
    @Volatile var displayRefreshHz: Float = 60f
    @Volatile var wideGamutActive: Boolean = false
    @Volatile var adpfActive: Boolean = false
    @Volatile var lastFrameMs: Double = 0.0
    @Volatile var liveFps: Double = 0.0

    private var hintSession: PerformanceHintManager.Session? = null
    private val powerManager: PowerManager? = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
    private val activityManager: ActivityManager? = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager

    init {
        val mi = ActivityManager.MemoryInfo()
        activityManager?.getMemoryInfo(mi)
        totalRamBytes = mi.totalMem.coerceAtLeast(4L shl 30)
        totalRamGB = totalRamBytes / 1_073_741_824.0

        tier = when {
            totalRamBytes >= 10L shl 30 -> Tier.PIXEL_PRO_HIGH_RAM
            totalRamBytes >= 6L shl 30 -> Tier.STANDARD
            else -> Tier.COMPACT
        }

        when (tier) {
            Tier.PIXEL_PRO_HIGH_RAM -> {
                // Pixel 6 Pro (12 GB LPDDR5, Tensor GS101 2xX1 + 2xA76 + 4xA55): huge native off-heap cache,
                // 4 native threads/job x 2 full-res export lanes = 8 active threads without 32-thread A55 contention!
                workingPhotos = 64
                decodedRaws = 6
                previewCacheBytes = 768L shl 20 // 768 MiB GPU+native preview pool
                neighborPrefetchRadius = 2      // Pre-decode N-2..N+2 in background
                rawWorkers = min(max(cpuCores - 2, 4), 6)
                magickLanes = min(max(cpuCores - 2, 4), 6)
                maxFullExportLanes = 4
                nativeThreads = min(max(cpuCores / 2, 4), 6)
            }
            Tier.STANDARD -> {
                workingPhotos = 36
                decodedRaws = 3
                previewCacheBytes = 256L shl 20
                neighborPrefetchRadius = 1
                rawWorkers = min(max(cpuCores - 2, 3), 5)
                magickLanes = min(max(cpuCores - 2, 3), 5)
                maxFullExportLanes = 2
                nativeThreads = min(max(cpuCores / 2, 4), 6)
            }
            Tier.COMPACT -> {
                workingPhotos = 16
                decodedRaws = 2
                previewCacheBytes = 96L shl 20
                neighborPrefetchRadius = 0
                rawWorkers = min(max(cpuCores / 2, 2), 4)
                magickLanes = 3
                maxFullExportLanes = 1
                nativeThreads = min(cpuCores, 4)
            }
        }
    }

    fun availableRamBytes(): Long {
        val mi = ActivityManager.MemoryInfo()
        activityManager?.getMemoryInfo(mi)
        return mi.availMem
    }

    fun thermalStatus(): Int = powerManager?.currentThermalStatus ?: PowerManager.THERMAL_STATUS_NONE

    fun thermalLabel(): String = when (thermalStatus()) {
        PowerManager.THERMAL_STATUS_NONE -> "Nominal"
        PowerManager.THERMAL_STATUS_LIGHT -> "Light"
        PowerManager.THERMAL_STATUS_MODERATE -> "Moderate"
        PowerManager.THERMAL_STATUS_SEVERE -> "Severe"
        PowerManager.THERMAL_STATUS_CRITICAL, PowerManager.THERMAL_STATUS_EMERGENCY, PowerManager.THERMAL_STATUS_SHUTDOWN -> "Critical"
        else -> "Nominal"
    }

    fun isPowerSave(): Boolean = powerManager?.isPowerSaveMode == true

    /** Dynamic export concurrency respecting 12 GB RAM headroom AND Tensor GS101 thermal envelope. */
    fun exportLanes(pixels: Int, large: Boolean): Int {
        if (isPowerSave()) return 1
        val thermal = thermalStatus()
        if (thermal >= PowerManager.THERMAL_STATUS_SEVERE) return 1
        // Full-res large exports spawn nativeThreads per lane; cap at 2 lanes to avoid oversubscribing big cores & thermal throttling
        val laneCeiling = if (large) min(maxFullExportLanes, 2) else maxFullExportLanes
        val thermalCap = if (thermal >= PowerManager.THERMAL_STATUS_MODERATE) min(laneCeiling, 2) else laneCeiling
        val avail = availableRamBytes()
        val perLaneEst = if (large) max(pixels.toLong() * 16L, 250L shl 20) else 120L shl 20
        val memCap = ((avail - (1L shl 30)).coerceAtLeast(perLaneEst) / perLaneEst).toInt().coerceAtLeast(1)
        return min(thermalCap, min(memCap, laneCeiling)).coerceAtLeast(1)
    }

    /** Android Dynamic Performance Framework (ADPF): hints Tensor GS101 scheduler for smooth 120 Hz frames. */
    fun attachRenderThread(tid: Int, targetHz: Float) {
        displayRefreshHz = targetHz
        if (Build.VERSION.SDK_INT < 31) return
        try {
            hintSession?.close()
            val mgr = context.getSystemService(Context.PERFORMANCE_HINT_SERVICE) as? PerformanceHintManager ?: return
            val targetNs = (1_000_000_000L / targetHz.coerceIn(60f, 120f)).toLong()
            hintSession = mgr.createHintSession(intArrayOf(tid), targetNs)
            adpfActive = hintSession != null
        } catch (_: Throwable) {
            adpfActive = false
        }
    }

    fun reportRenderDurationNs(durationNs: Long) {
        if (durationNs <= 0L) return
        lastFrameMs = durationNs / 1_000_000.0
        try {
            hintSession?.reportActualWorkDuration(durationNs)
        } catch (_: Throwable) {}
    }

    fun closeHintSession() {
        try { hintSession?.close() } catch (_: Throwable) {}
        hintSession = null
        adpfActive = false
    }
}
