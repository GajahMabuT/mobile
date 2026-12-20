package org.lichess.mobileV2

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Rect
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.core.view.ViewCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.util.Locale
import kotlin.concurrent.thread
import kotlin.math.abs

class MainActivity: FlutterActivity() {
  private val GESTURES_CHANNEL = "mobile.lichess.org/gestures_exclusion"
  private val SYSTEM_CHANNEL = "mobile.lichess.org/system"
  private val SHARE_CHANNEL = "mobile.lichess.org/share"
  private val SHARE_EVENTS_CHANNEL = "mobile.lichess.org/share/events"
  private val LIVE_UCI_CHANNEL = "mobile.lichess.org/live_uci"
  private val LIVE_UCI_EVENTS_CHANNEL = "mobile.lichess.org/live_uci/events"

  // PGN the app was cold-started with, served once via the `getInitialPgn` method
  // call. Also holds a PGN shared while running if Flutter isn't listening yet.
  private var initialPgn: String? = null
  private var shareEventSink: EventChannel.EventSink? = null
  private var liveUciRunner: LiveUciEngineRunner? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    installSplashScreen()
    initialPgn = readPgnFromIntent(intent)
    super.onCreate(savedInstanceState)
  }

  override fun onDestroy() {
    liveUciRunner?.stopEngine()
    liveUciRunner = null
    super.onDestroy()
  }

  // Deep links (study/broadcast/puzzle/share/open-web, etc.) delivered while the app is already
  // running arrive here. Flutter's default handling leaves getIntent() pointing at the stale launch
  // intent, so app_links would read the wrong URI; setIntent() updates the activity's current intent
  // to the freshly received one so app_links surfaces it correctly. (OAuth callbacks no longer pass
  // through here — flutter_appauth captures them in its own RedirectUriReceiverActivity.)
  override fun onNewIntent(intent: Intent) {
    setIntent(intent)
    super.onNewIntent(intent)
    readPgnFromIntent(intent)?.let { pgn ->
      val sink = shareEventSink
      if (sink != null) sink.success(pgn) else initialPgn = pgn
    }
  }

  // Reads the text of a shared/opened PGN file or shared plain text.
  private fun readPgnFromIntent(intent: Intent?): String? {
    if (intent?.action == Intent.ACTION_SEND) {
      val text = intent.getStringExtra(Intent.EXTRA_TEXT)
      if (!text.isNullOrBlank()) {
        return text
      }
    }
    val uri: Uri? = when (intent?.action) {
      Intent.ACTION_VIEW -> intent.data
      Intent.ACTION_SEND -> {
        @Suppress("DEPRECATION")
        intent.getParcelableExtra(Intent.EXTRA_STREAM)
      }
      else -> null
    }
    return uri?.let {
      try {
        contentResolver.openInputStream(it)?.use { stream ->
          stream.readBytes().toString(Charsets.UTF_8)
        }
      } catch (e: Exception) {
        Log.w("SharePgn", "Failed to read shared PGN", e)
        null
      }
    }
  }

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, GESTURES_CHANNEL).setMethodCallHandler {
      call, result ->
      if (call.method == "setSystemGestureExclusionRects") {
        val arguments = call.arguments as List<Map<String, Int>>
        val decodedRects = decodeExclusionRects(arguments)
        ViewCompat.setSystemGestureExclusionRects(activity.window.decorView, decodedRects)
        result.success(null)
      } else {
        result.notImplemented()
      }
    }

    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_CHANNEL).setMethodCallHandler {
      call, result ->
      when (call.method) {
          "clearApplicationUserData" -> {
            val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            result.success(activityManager.clearApplicationUserData())
          }
          "getTotalRam" -> {
            val memoryInfo = getAvailableMemory()
            val totalMemInMb = memoryInfo.totalMem / 1048576L
            result.success(totalMemInMb.toInt())
          }
          // Returns the default browser's package and version, used to attribute login failures.
          "getDefaultBrowser" -> {
            result.success(getDefaultBrowserInfo())
          }
          // "getAvailableRam" -> {
          //   val memoryInfo = getAvailableMemory()
          //   val availMemInMb = memoryInfo.availMem / 1048576L
          //   result.success(availMemInMb.toInt())
          // }
          else -> {
            result.notImplemented()
          }
      }
    }

    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL).setMethodCallHandler {
      call, result ->
      if (call.method == "getInitialPgn") {
        result.success(initialPgn)
        initialPgn = null
      } else {
        result.notImplemented()
      }
    }

    EventChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_EVENTS_CHANNEL).setStreamHandler(
      object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          shareEventSink = events
        }

        override fun onCancel(arguments: Any?) {
          shareEventSink = null
        }
      }
    )

    val runner = liveUciRunner ?: LiveUciEngineRunner(applicationContext).also {
      liveUciRunner = it
    }

    EventChannel(flutterEngine.dartExecutor.binaryMessenger, LIVE_UCI_EVENTS_CHANNEL).setStreamHandler(
      object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          runner.setEventSink(events)
        }

        override fun onCancel(arguments: Any?) {
          runner.setEventSink(null)
        }
      }
    )

    MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LIVE_UCI_CHANNEL).setMethodCallHandler {
      call, result ->
      when (call.method) {
        "listEngines" -> {
          result.success(runner.discoverEngines())
        }
        "startEngine" -> {
          val engineId = call.argument<String>("engineId") ?: ""
          result.success(runner.startEngine(engineId))
        }
        "analyze" -> {
          val fen = call.argument<String>("fen") ?: ""
          val depth = call.argument<Int>("depth") ?: 12
          runner.analyzePosition(fen, depth)
          result.success(true)
        }
        "stopSearch" -> {
          runner.stopSearch()
          result.success(true)
        }
        "stopEngine" -> {
          runner.stopEngine()
          result.success(true)
        }
        else -> result.notImplemented()
      }
    }
  }

private fun decodeExclusionRects(inputRects: List<Map<String, Int>>): List<Rect> =
    inputRects.mapNotNull { item ->
        val left = item["left"]
        val top = item["top"]
        val right = item["right"]
        val bottom = item["bottom"]

        // If any of these are null, the whole block returns null
        if (left != null && top != null && right != null && bottom != null) {
            Rect(left, top, right, bottom)
        } else {
            // Log a warning instead
            Log.w("RectDecoder", "Skipping malformed rect: $item")
            null
        }
    }

  private fun getAvailableMemory(): ActivityManager.MemoryInfo {
    val activityManager = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
    return ActivityManager.MemoryInfo().also { memoryInfo ->
        activityManager.getMemoryInfo(memoryInfo)
    }
  }

  private fun getDefaultBrowserInfo(): Map<String, String?>? {
    return try {
      val pm = packageManager
      val browserIntent = Intent(Intent.ACTION_VIEW, Uri.parse("https://lichess.org"))
      val resolveInfo = pm.resolveActivity(browserIntent, PackageManager.MATCH_DEFAULT_ONLY)
      val pkg = resolveInfo?.activityInfo?.packageName ?: return null
      val version = try {
        pm.getPackageInfo(pkg, 0).versionName
      } catch (e: Exception) {
        null
      }
      mapOf("package" to pkg, "version" to version)
    } catch (e: Exception) {
      null
    }
  }
}

private class LiveUciEngineRunner(private val appContext: Context) {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val writeLock = Any()

  @Volatile private var eventSink: EventChannel.EventSink? = null
  @Volatile private var process: Process? = null
  @Volatile private var writer: BufferedWriter? = null
  @Volatile private var currentEngineId: String = ""
  @Volatile private var currentEngineName: String = ""
  @Volatile private var activeWhiteToMove: Boolean = true
  @Volatile private var targetDepth: Int = 12
  @Volatile private var lastInfoPayload: Map<String, Any?>? = null

  fun setEventSink(sink: EventChannel.EventSink?) {
    eventSink = sink
  }

  fun discoverEngines(): List<Map<String, String>> {
    val libDir = File(appContext.applicationInfo.nativeLibraryDir)
    if (!libDir.exists() || !libDir.isDirectory) return emptyList()
    val files = libDir.listFiles { f ->
      f.isFile && f.name.startsWith("libengine_") && f.name.endsWith(".so")
    } ?: emptyArray()

    return files.map { f ->
      val rawId = f.name.removePrefix("libengine_").removeSuffix(".so").lowercase(Locale.US)
      val (name, rating) = when (rawId) {
        "bbc" -> "BBC 1.1" to "~2096 Elo"
        "baislicka" -> "Baislicka" to "~2200 Elo"
        "bbc10" -> "BBC 1.0" to "~1960 Elo"
        else -> rawId.replaceFirstChar { it.uppercase() } to "UCI"
      }
      mapOf(
        "id" to rawId,
        "name" to name,
        "rating" to rating,
        "path" to f.absolutePath
      )
    }.sortedBy {
      when (it["id"]) {
        "bbc" -> 0
        "baislicka" -> 1
        "bbc10" -> 2
        else -> 3
      }
    }
  }

  fun startEngine(engineId: String): Boolean {
    stopEngine()
    val engines = discoverEngines()
    val chosen = engines.firstOrNull { it["id"] == engineId } ?: engines.firstOrNull() ?: run {
      emitStatus("Engine UCI tidak ditemukan di APK")
      return false
    }
    val binPath = chosen["path"] ?: return false
    val binFile = File(binPath)
    if (!binFile.exists()) {
      emitStatus("Binary tidak ditemukan: ${chosen["name"]}")
      return false
    }

    return try {
      val pb = ProcessBuilder(binFile.absolutePath)
      pb.redirectErrorStream(true)
      val proc = pb.start()
      process = proc
      writer = BufferedWriter(OutputStreamWriter(proc.outputStream))
      currentEngineId = chosen["id"] ?: ""
      currentEngineName = "${chosen["name"]} (${chosen["rating"]})"

      thread(name = "lichess-live-uci-$currentEngineId", isDaemon = true) {
        try {
          BufferedReader(InputStreamReader(proc.inputStream)).use { br ->
            var line: String?
            while (br.readLine().also { line = it } != null) {
              parseUciLine(line!!.trim())
            }
          }
        } catch (_: Exception) {
        }
      }

      sendRaw("uci")
      sendRaw("setoption name Hash value 32")
      sendRaw("isready")
      emitStatus("Siap: $currentEngineName")
      true
    } catch (e: Exception) {
      Log.e("LiveUci", "Failed to start engine", e)
      emitStatus("Gagal mulai engine: ${e.message}")
      false
    }
  }

  fun analyzePosition(fen: String, depth: Int) {
    if (fen.isBlank()) return
    if (process == null) {
      if (!startEngine(currentEngineId)) return
    }
    val cleanFen = sanitizeFen(fen)
    activeWhiteToMove = cleanFen.split(" ").getOrNull(1) != "b"
    targetDepth = depth
    lastInfoPayload = null

    synchronized(writeLock) {
      sendRawUnlocked("stop")
      sendRawUnlocked("isready")
      sendRawUnlocked("position fen $cleanFen")
      sendRawUnlocked("go depth $depth")
    }
    emitStatus("Analisa $currentEngineName (d$depth)...")
  }

  fun stopSearch() {
    sendRaw("stop")
  }

  fun stopEngine() {
    try {
      sendRaw("stop")
      sendRaw("quit")
    } catch (_: Exception) {
    }
    try {
      writer?.close()
    } catch (_: Exception) {
    }
    try {
      process?.destroy()
      process?.destroyForcibly()
    } catch (_: Exception) {
    }
    writer = null
    process = null
  }

  private fun sanitizeFen(fen: String): String {
    val parts = fen.trim().split(Regex("\\s+"))
    if (parts.isEmpty()) return fen
    val boardPart = parts[0].replace(Regex("\\[.*?\\]"), "")
    val turn = parts.getOrNull(1) ?: "w"
    val castling = parts.getOrNull(2) ?: "-"
    val ep = parts.getOrNull(3) ?: "-"
    val hmc = parts.getOrNull(4) ?: "0"
    val fmn = parts.getOrNull(5) ?: "1"
    return "$boardPart $turn $castling $ep $hmc $fmn"
  }

  private fun sendRaw(cmd: String) {
    synchronized(writeLock) {
      sendRawUnlocked(cmd)
    }
  }

  private fun sendRawUnlocked(cmd: String) {
    try {
      val w = writer ?: return
      w.write(cmd)
      w.newLine()
      w.flush()
    } catch (_: Exception) {
    }
  }

  private fun parseUciLine(line: String) {
    if (line.isEmpty()) return
    if (line.startsWith("info ")) {
      val tokens = line.split(Regex("\\s+"))
      var depth = 0
      var scoreCp: Int? = null
      var scoreMate: Int? = null
      var nps = 0L
      var pvStart = -1

      var i = 1
      while (i < tokens.size) {
        when (tokens[i]) {
          "depth" -> {
            depth = tokens.getOrNull(i + 1)?.toIntOrNull() ?: depth
            i += 2
          }
          "score" -> {
            val kind = tokens.getOrNull(i + 1)
            val v = tokens.getOrNull(i + 2)?.toIntOrNull()
            if (kind == "cp" && v != null) scoreCp = v
            if (kind == "mate" && v != null) scoreMate = v
            i += 3
          }
          "nps" -> {
            nps = tokens.getOrNull(i + 1)?.toLongOrNull() ?: nps
            i += 2
          }
          "pv" -> {
            pvStart = i + 1
            break
          }
          else -> i++
        }
      }

      if (pvStart in 1 until tokens.size && depth > 0) {
        val pvMoves = tokens.subList(pvStart, tokens.size).filter { it.length >= 4 }
        if (pvMoves.isEmpty()) return

        val sign = if (activeWhiteToMove) 1 else -1
        val evalWhiteCp: Int
        val scoreText: String
        if (scoreMate != null) {
          val wm = scoreMate * sign
          evalWhiteCp = if (wm >= 0) 10000 else -10000
          scoreText = if (wm >= 0) "+M${abs(wm)}" else "-M${abs(wm)}"
        } else {
          val cp = (scoreCp ?: 0) * sign
          evalWhiteCp = cp
          scoreText = String.format(Locale.US, "%+.2f", cp / 100.0)
        }

        val payload = mapOf<String, Any?>(
          "type" to "info",
          "engine" to currentEngineName,
          "depth" to depth,
          "targetDepth" to targetDepth,
          "scoreText" to scoreText,
          "evalWhiteCp" to evalWhiteCp,
          "bestMove" to pvMoves[0],
          "ponderMove" to pvMoves.getOrNull(1),
          "pv" to pvMoves.take(7).joinToString(" "),
          "nps" to nps.toInt(),
          "isFinal" to false
        )
        lastInfoPayload = payload
        emitMap(payload)
      }
    } else if (line.startsWith("bestmove ")) {
      val parts = line.split(Regex("\\s+"))
      val bm = parts.getOrNull(1) ?: return
      if (bm == "(none)" || bm == "0000") return
      val ponder = if (parts.getOrNull(2) == "ponder") parts.getOrNull(3) else null
      val prev = lastInfoPayload
      val finalPayload = if (prev != null) {
        prev.toMutableMap().apply {
          this["type"] = "bestmove"
          this["bestMove"] = bm
          if (this["ponderMove"] == null && ponder != null) {
            this["ponderMove"] = ponder
          }
          this["isFinal"] = true
        }
      } else {
        mapOf<String, Any?>(
          "type" to "bestmove",
          "engine" to currentEngineName,
          "depth" to targetDepth,
          "targetDepth" to targetDepth,
          "scoreText" to "0.00",
          "evalWhiteCp" to 0,
          "bestMove" to bm,
          "ponderMove" to ponder,
          "pv" to bm,
          "nps" to 0,
          "isFinal" to true
        )
      }
      emitMap(finalPayload)
    }
  }

  private fun emitStatus(msg: String) {
    emitMap(mapOf("type" to "status", "message" to msg))
  }

  private fun emitMap(payload: Map<String, Any?>) {
    mainHandler.post {
      try {
        eventSink?.success(payload)
      } catch (_: Exception) {
      }
    }
  }
}
