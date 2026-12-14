package com.tekskillz.lensbridge

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * 1-Tap Android Quick Settings Tile ("LensBridge Camera") allowing users to arm
 * Continuity OLED Blackout Dock mode immediately when clipping their Samsung or
 * Redmi phone onto a MacBook lid without hunting for the launcher icon.
 */
class QuickMountTileService : TileService() {
    companion object {
        const val EXTRA_QUICK_MOUNT_ARM = "com.tekskillz.lensbridge.QUICK_MOUNT_ARM"
    }

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = if (CompanionBleService.stationaryMounted) {
                Tile.STATE_ACTIVE
            } else {
                Tile.STATE_INACTIVE
            }
            label = "LensBridge"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                subtitle = "Mac Camera"
            }
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra(EXTRA_QUICK_MOUNT_ARM, true)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pi = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            startActivityAndCollapse(pi)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(launchIntent)
        }
    }
}
