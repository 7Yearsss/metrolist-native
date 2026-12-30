package com.metrolist.shared.playback

import com.metrolist.shared.ui.playback.PlaybackController
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Read-only presentation snapshot and commands for the optional SwiftUI iOS player surface. */
data class IosNativeMiniPlayerSnapshot(
    val hasSong: Boolean,
    val songId: String?,
    val title: String,
    val artist: String,
    val artworkUrl: String?,
    val positionMs: Long,
    val durationMs: Long,
    val isPlaying: Boolean,
    val canSkipNext: Boolean,
    val canSkipPrevious: Boolean,
    val isNativePresented: Boolean,
    val isMiniPlayerVisible: Boolean,
    val boundsX: Double,
    val boundsY: Double,
    val boundsWidth: Double,
    val boundsHeight: Double,
)

object IosNativeMiniPlayerBridge {
    private var controller: PlaybackController? = null
    private val _nativePresentation = MutableStateFlow(true)
    val nativePresentation: StateFlow<Boolean> = _nativePresentation.asStateFlow()
    private var boundsX = 0.0
    private var boundsY = 0.0
    private var boundsWidth = 0.0
    private var boundsHeight = 0.0
    private var miniPlayerVisible = true

    fun bind(value: PlaybackController) {
        controller = value
    }

    fun unbind(value: PlaybackController) {
        if (controller === value) controller = null
    }

    fun setNativePresented(presented: Boolean) {
        _nativePresentation.value = presented
    }

    fun updateMiniPlayerBounds(x: Double, y: Double, width: Double, height: Double) {
        boundsX = x
        boundsY = y
        boundsWidth = width
        boundsHeight = height
    }

    fun setMiniPlayerVisible(visible: Boolean) {
        miniPlayerVisible = visible
    }

    fun snapshot(): IosNativeMiniPlayerSnapshot {
        val playback = controller?.state?.value
        val song = playback?.currentSong
        return IosNativeMiniPlayerSnapshot(
            hasSong = song != null,
            songId = song?.id,
            title = song?.title.orEmpty(),
            artist = song?.artists?.joinToString { it.name }.orEmpty(),
            artworkUrl = song?.thumbnail,
            positionMs = playback?.positionMs ?: 0L,
            durationMs = playback?.durationMs ?: 0L,
            isPlaying = playback?.isPlaying == true,
            canSkipNext = playback?.canSkipNext() == true,
            canSkipPrevious = playback?.canSkipPrevious == true,
            isNativePresented = _nativePresentation.value,
            isMiniPlayerVisible = miniPlayerVisible,
            boundsX = boundsX,
            boundsY = boundsY,
            boundsWidth = boundsWidth,
            boundsHeight = boundsHeight,
        )
    }

    fun togglePlayback() {
        controller?.togglePlayPause()
    }

    fun skipNext() {
        controller?.skipToNext()
    }

    fun skipPrevious() {
        controller?.skipToPrevious()
    }

    fun commitSeek(songId: String, positionMs: Long) {
        val active = controller ?: return
        if (active.state.value.currentSong?.id != songId) return
        val duration = active.state.value.durationMs
        active.seekTo(positionMs.coerceIn(0L, duration.coerceAtLeast(0L)))
    }
}
