package com.cholokolkata.cholo_kolkata

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.IBinder
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import java.io.File
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.text.SpannableString
import android.text.Spanned
import android.text.style.RelativeSizeSpan
import android.text.style.StyleSpan
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.max
import kotlin.math.min

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.cholokolkata/live_notification"
    private val NOTIFICATION_CHANNEL_ID = LiveBusNotificationRenderer.NOTIFICATION_CHANNEL_ID

    private var pendingRouteNo: String? = null
    private var pendingRouteId: Int? = null
    private var methodChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        handleNotificationIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleNotificationIntent(intent)
    }

    private fun handleNotificationIntent(intent: Intent?) {
        if (intent?.getStringExtra("navigate_to") == "live_track") {
            val rNo = intent.getStringExtra("route_no")
            val rId = intent.getIntExtra("route_id", 0)
            pendingRouteNo = rNo
            pendingRouteId = rId
            if (rNo != null) {
                methodChannel?.invokeMethod(
                    "onNotificationOpened",
                    mapOf("routeNo" to rNo, "routeId" to rId)
                )
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        createNotificationChannel()

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel = channel

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialNotificationPayload" -> {
                    if (pendingRouteNo != null) {
                        val map = mapOf("routeNo" to pendingRouteNo, "routeId" to pendingRouteId)
                        pendingRouteNo = null
                        pendingRouteId = null
                        result.success(map)
                    } else {
                        result.success(null)
                    }
                }
                "showCustomLiveNotification" -> {
                    val id = call.argument<Int>("id") ?: 818
                    val routeNo = call.argument<String>("routeNo") ?: ""
                    val origin = call.argument<String>("origin") ?: ""
                    val destination = call.argument<String>("destination") ?: ""
                    val nextStop = call.argument<String>("nextStop") ?: ""
                    val titleText = call.argument<String>("titleText") ?: ""
                    val distStr = call.argument<String>("distStr") ?: ""
                    val speedStr = call.argument<String>("speedStr") ?: "Speed: 0 km/h"
                    val etaStr = call.argument<String>("etaStr") ?: ""
                    val arrivalTimeStr = call.argument<String>("arrivalTimeStr") ?: ""
                    val progress = (call.argument<Double>("progress") ?: 0.25).toFloat()
                    val isArrived = call.argument<Boolean>("isArrived") ?: false

                    val svcIntent = Intent(this, BusLiveTrackingService::class.java).apply {
                        putExtra("id", id)
                        putExtra("routeNo", routeNo)
                        putExtra("origin", origin)
                        putExtra("destination", destination)
                        putExtra("nextStop", nextStop)
                        putExtra("titleText", titleText)
                        putExtra("distStr", distStr)
                        putExtra("speedStr", speedStr)
                        putExtra("etaStr", etaStr)
                        putExtra("arrivalTimeStr", arrivalTimeStr)
                        putExtra("progress", progress)
                        putExtra("isArrived", isArrived)
                    }
                    try {
                        ContextCompat.startForegroundService(this, svcIntent)
                    } catch (_: Exception) {
                        val built = LiveBusNotificationRenderer.buildNotification(
                            context = this,
                            id = id,
                            routeNo = routeNo,
                            origin = origin,
                            destination = destination,
                            nextStop = nextStop,
                            titleText = titleText,
                            distStr = distStr,
                            speedStr = speedStr,
                            etaStr = etaStr,
                            arrivalTimeStr = arrivalTimeStr,
                            progress = progress,
                            isArrived = isArrived
                        )
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                        nm.notify(id, built)
                    }
                    result.success(true)
                }
                "cancelCustomLiveNotification" -> {
                    val id = call.argument<Int>("id") ?: 818
                    stopService(Intent(this, BusLiveTrackingService::class.java))
                    LiveBusNotificationRenderer.clearState(id)
                    val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    notificationManager.cancel(id)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        val updaterChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.cholokolkata/app_updater")
        updaterChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppInfo" -> {
                    try {
                        val pInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
                        } else {
                            @Suppress("DEPRECATION")
                            packageManager.getPackageInfo(packageName, 0)
                        }
                        val vCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            pInfo.longVersionCode
                        } else {
                            @Suppress("DEPRECATION")
                            pInfo.versionCode.toLong()
                        }
                        result.success(mapOf(
                            "versionName" to (pInfo.versionName ?: "1.0.0"),
                            "versionCode" to vCode.toInt()
                        ))
                    } catch (e: Exception) {
                        result.success(mapOf("versionName" to "1.0.0", "versionCode" to 1))
                    }
                }
                "getCacheDir" -> {
                    result.success(cacheDir.absolutePath)
                }
                "openExternalApp" -> {
                    val pkgName = call.argument<String>("packageName") ?: ""
                    val deepLinkUrl = call.argument<String>("deepLinkUrl") ?: ""
                    val fallbackToBrowser = call.argument<Boolean>("fallbackToBrowser") ?: false
                    try {
                        val launchIntent = if (pkgName.isNotEmpty()) {
                            packageManager.getLaunchIntentForPackage(pkgName)
                        } else null

                        if (launchIntent != null) {
                            if (deepLinkUrl.isNotEmpty()) {
                                try {
                                    val deepIntent = Intent(Intent.ACTION_VIEW, Uri.parse(deepLinkUrl)).apply {
                                        setPackage(pkgName)
                                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    }
                                    startActivity(deepIntent)
                                    result.success("opened_deep_link")
                                    return@setMethodCallHandler
                                } catch (_: Exception) {}
                            }
                            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(launchIntent)
                            result.success("opened_app")
                            return@setMethodCallHandler
                        }

                        if (fallbackToBrowser && deepLinkUrl.isNotEmpty()) {
                            val browserIntent = Intent(Intent.ACTION_VIEW, Uri.parse(deepLinkUrl)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(browserIntent)
                            result.success("opened_browser")
                            return@setMethodCallHandler
                        }

                        if (pkgName.isNotEmpty()) {
                            try {
                                val marketIntent = Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=$pkgName")).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(marketIntent)
                                result.success("opened_playstore")
                                return@setMethodCallHandler
                            } catch (_: Exception) {
                                val webStore = Intent(Intent.ACTION_VIEW, Uri.parse("https://play.google.com/store/apps/details?id=$pkgName")).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(webStore)
                                result.success("opened_playstore_web")
                                return@setMethodCallHandler
                            }
                        }
                        result.success("failed")
                    } catch (e: Exception) {
                        result.success("failed")
                    }
                }
                "openUrl" -> {
                    val url = call.argument<String>("url") ?: ""
                    val isPlayStore = call.argument<Boolean>("isPlayStore") ?: false
                    try {
                        if (isPlayStore && url.contains("id=")) {
                            val idPart = url.substringAfter("id=").substringBefore("&")
                            try {
                                val marketIntent = Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=$idPart")).apply {
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(marketIntent)
                                result.success(true)
                                return@setMethodCallHandler
                            } catch (_: Exception) {}
                        }
                        val browserIntent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(browserIntent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath") ?: ""
                    val file = File(filePath)
                    if (!file.exists()) {
                        result.error("NO_FILE", "Downloaded APK file not found", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(uri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(installIntent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("INSTALL_ERR", e.message ?: "Failed to launch installer", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun createNotificationChannel() {
        LiveBusNotificationRenderer.ensureChannel(this)
    }
}

object LiveBusNotificationRenderer {
    const val NOTIFICATION_CHANNEL_ID = "cholo_kolkata_live_tracking_v2"
    private var cachedBitmapKey: String? = null
    private var cachedBitmap: Bitmap? = null
    private val activePostedIds = mutableSetOf<Int>()

    fun clearState(id: Int) {
        activePostedIds.remove(id)
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val name = "Live Bus Trip Tracking"
            val descriptionText = "Ongoing bus tracking showing upcoming stop, distance, speed and arrival"
            val importance = NotificationManager.IMPORTANCE_LOW
            val channel = NotificationChannel(NOTIFICATION_CHANNEL_ID, name, importance).apply {
                description = descriptionText
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(channel)
        }
    }

    fun buildNotification(
        context: Context,
        id: Int,
        routeNo: String,
        origin: String,
        destination: String,
        nextStop: String,
        titleText: String,
        distStr: String,
        speedStr: String,
        etaStr: String,
        arrivalTimeStr: String,
        progress: Float,
        isArrived: Boolean
    ): Notification {
        ensureChannel(context)
        val clampedProgress = if (isArrived) 1.0f else progress.coerceIn(0.03f, 0.99f)
        val quantizedPct = (clampedProgress * 50f).toInt()
        val bitmapKey = "$origin|$destination|$etaStr|$arrivalTimeStr|$quantizedPct|$isArrived"
        val cardBitmap = if (cachedBitmapKey == bitmapKey && cachedBitmap != null && !cachedBitmap!!.isRecycled) {
            cachedBitmap!!
        } else {
            val fresh = drawTripCardBitmap(
                origin = origin,
                destination = destination,
                etaStr = etaStr,
                arrivalTimeStr = arrivalTimeStr,
                progress = quantizedPct / 50f,
                isArrived = isArrived
            )
            cachedBitmapKey = bitmapKey
            cachedBitmap = fresh
            fresh
        }

        val contentIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra("navigate_to", "live_track")
            putExtra("route_id", id)
            putExtra("route_no", routeNo)
        }
        val contentPendingIntent = PendingIntent.getActivity(
            context, id, contentIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val dismissIntent = Intent(context, NotificationDismissReceiver::class.java).apply {
            action = "ACTION_DISMISS_TRIP"
            putExtra("notification_id", id)
        }
        val dismissPendingIntent = PendingIntent.getBroadcast(
            context, id, dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val resolvedTitle = if (titleText.isNotEmpty()) titleText else {
            if (isArrived) "Arrived at $destination" else "$distStr to $nextStop"
        }
        val titleSpan = SpannableString(resolvedTitle).apply {
            setSpan(StyleSpan(Typeface.BOLD), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
            setSpan(RelativeSizeSpan(1.15f), 0, length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        }

        val bigPictureStyle = NotificationCompat.BigPictureStyle()
            .bigPicture(cardBitmap)
            .setBigContentTitle(titleSpan)
            .setSummaryText(speedStr)

        val isUpdate = !activePostedIds.add(id)
        val builder = NotificationCompat.Builder(context, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_bus_white)
            .setSubText(routeNo)
            .setContentTitle(titleSpan)
            .setContentText(speedStr)
            .setStyle(bigPictureStyle)
            .addAction(0, "Dismiss", dismissPendingIntent)
            .setContentIntent(contentPendingIntent)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(isUpdate)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setColor(if (isArrived) 0xFF2E7D32.toInt() else 0xFF0288D1.toInt())

        return builder.build()
    }

    private fun drawTripCardBitmap(
        origin: String,
        destination: String,
        etaStr: String,
        arrivalTimeStr: String,
        progress: Float,
        isArrived: Boolean
    ): Bitmap {
        val width = 1040
        val height = 340
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)

        val cardPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor(if (isArrived) "#132A1D" else "#201422")
            style = Paint.Style.FILL
        }
        canvas.drawRoundRect(RectF(0f, 0f, width.toFloat(), height.toFloat()), 28f, 28f, cardPaint)

        val topTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 35f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val cleanOrigin = if (origin.length > 24) origin.substring(0, 22) + "..." else origin
        val cleanDest = if (destination.length > 22) destination.substring(0, 20) + "..." else destination
        canvas.drawText(cleanOrigin, 48f, 76f, topTextPaint)
        val destWidth = topTextPaint.measureText(cleanDest)
        canvas.drawText(cleanDest, width - 48f - destWidth, 76f, topTextPaint)

        val trackStartX = 54f
        val trackEndX = width - 54f
        val trackY = 172f

        val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor(if (isArrived) "#2E7D32" else "#633934")
            strokeWidth = 16f
            strokeCap = Paint.Cap.ROUND
            style = Paint.Style.STROKE
        }
        canvas.drawLine(trackStartX, trackY, trackEndX, trackY, trackPaint)

        val busX = trackStartX + progress * (trackEndX - trackStartX)
        val doneTrackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.parseColor(if (isArrived) "#4CAF50" else "#0288D1")
            strokeWidth = 16f
            strokeCap = Paint.Cap.ROUND
            style = Paint.Style.STROKE
        }
        canvas.drawLine(trackStartX, trackY, busX, trackY, doneTrackPaint)

        val endDotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        canvas.drawCircle(trackEndX, trackY, 8f, endDotPaint)

        canvas.drawCircle(busX, trackY, 28f, endDotPaint)
        val badgeColor = Color.parseColor(if (isArrived) "#2E7D32" else "#0288D1")
        val pinInnerPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = badgeColor
            style = Paint.Style.FILL
        }
        canvas.drawCircle(busX, trackY, 24f, pinInnerPaint)

        val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        canvas.drawRoundRect(RectF(busX - 12f, trackY - 13f, busX + 12f, trackY + 10f), 4f, 4f, iconPaint)
        val windowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = badgeColor
            style = Paint.Style.FILL
        }
        canvas.drawRoundRect(RectF(busX - 9f, trackY - 11f, busX + 9f, trackY - 3f), 2f, 2f, windowPaint)
        canvas.drawCircle(busX - 6.5f, trackY + 12f, 3f, iconPaint)
        canvas.drawCircle(busX + 6.5f, trackY + 12f, 3f, iconPaint)

        val bottomTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (isArrived) Color.parseColor("#A5D6A7") else Color.WHITE
            textSize = 33f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val cleanEta = if (etaStr.isNotEmpty()) etaStr else "On Schedule"
        canvas.drawText(cleanEta, 48f, 276f, bottomTextPaint)

        val arrivalPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (isArrived) Color.parseColor("#66BB6A") else Color.WHITE
            textSize = 33f
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val cleanArrival = if (arrivalTimeStr.isNotEmpty()) arrivalTimeStr else "In Transit"
        val arrivalWidth = arrivalPaint.measureText(cleanArrival)
        canvas.drawText(cleanArrival, width - 48f - arrivalWidth, 276f, arrivalPaint)

        return bitmap
    }
}

class BusLiveTrackingService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) return START_NOT_STICKY
        val id = intent.getIntExtra("id", 818)
        val notification = LiveBusNotificationRenderer.buildNotification(
            context = this,
            id = id,
            routeNo = intent.getStringExtra("routeNo") ?: "",
            origin = intent.getStringExtra("origin") ?: "",
            destination = intent.getStringExtra("destination") ?: "",
            nextStop = intent.getStringExtra("nextStop") ?: "",
            titleText = intent.getStringExtra("titleText") ?: "",
            distStr = intent.getStringExtra("distStr") ?: "",
            speedStr = intent.getStringExtra("speedStr") ?: "",
            etaStr = intent.getStringExtra("etaStr") ?: "",
            arrivalTimeStr = intent.getStringExtra("arrivalTimeStr") ?: "",
            progress = intent.getFloatExtra("progress", 0.25f),
            isArrived = intent.getBooleanExtra("isArrived", false)
        )

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(id, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            } else {
                startForeground(id, notification)
            }
        } catch (_: Exception) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(id, notification)
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        super.onDestroy()
    }
}

/**
 * BroadcastReceiver triggered when the user taps "Dismiss" in the custom notification
 */
class NotificationDismissReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra("notification_id", 0)
        context.stopService(Intent(context, BusLiveTrackingService::class.java))
        LiveBusNotificationRenderer.clearState(id)
        val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.cancel(id)
    }
}
