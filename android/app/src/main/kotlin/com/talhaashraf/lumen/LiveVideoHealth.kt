package com.talhaashraf.lumen

/** Sampled by the existing two-second watchdog for the primary live TV player. */
internal class LiveVideoHealth {
    data class Sample(
        val timeMs: Long,
        val positionMs: Long,
        val rendered: Int,
        val queued: Int,
        val offsets: Int,
        val totalOffsetUs: Long
    )

    private var previous: Sample? = null
    private var unhealthyMs = 0L
    private var reopened = false

    fun resetSamples() {
        previous = null
        unhealthyMs = 0
    }

    fun newChannel() {
        resetSamples()
        reopened = false
    }

    fun needsReopen(current: Sample): Boolean {
        val prior = previous
        previous = current
        if (reopened || prior == null) return false
        val elapsed = current.timeMs - prior.timeMs
        val advanced = current.positionMs - prior.positionMs
        val offsets = current.offsets - prior.offsets
        // Discontinuous timestamps, pauses and replaced decoders start a new window.
        if (elapsed !in 1_000L..4_000L || advanced !in elapsed / 2..elapsed * 2 ||
            current.rendered < prior.rendered || current.queued < prior.queued || offsets < 0
        ) {
            unhealthyMs = 0
            return false
        }
        val pictureStalled = current.rendered == prior.rendered && current.queued > prior.queued
        val lateFrames = offsets >= 3 && (current.totalOffsetUs - prior.totalOffsetUs) / offsets <= -250_000L
        unhealthyMs = if (pictureStalled || lateFrames) unhealthyMs + elapsed else 0
        if (unhealthyMs < 8_000L) return false
        reopened = true
        return true
    }
}
