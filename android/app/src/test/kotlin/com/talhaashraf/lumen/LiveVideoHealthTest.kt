package com.talhaashraf.lumen

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveVideoHealthTest {
    private val health = LiveVideoHealth()

    private fun sample(tick: Int, rendered: Int = tick * 50, queued: Int = tick * 50,
                       totalOffsetUs: Long = 0, positionMs: Long = tick * 2000L) =
        LiveVideoHealth.Sample(tick * 2000L, positionMs, rendered, queued, tick * 50, totalOffsetUs)

    @Test fun consistentlyLateFramesReopenOncePerChannel() {
        for (tick in 0..3) assertFalse(health.needsReopen(sample(tick, totalOffsetUs = -15_000_000L * tick)))
        assertTrue(health.needsReopen(sample(4, totalOffsetUs = -60_000_000L)))
        health.resetSamples()
        for (tick in 5..12) assertFalse(health.needsReopen(sample(tick, rendered = 1)))
        health.newChannel()
        for (tick in 0..3) assertFalse(health.needsReopen(sample(tick, rendered = 1)))
        assertTrue(health.needsReopen(sample(4, rendered = 1)))
    }

    @Test fun briefStallsAndHealthyPlaybackDoNotReopen() {
        for (tick in 0..3) assertFalse(health.needsReopen(sample(tick, rendered = 0)))
        for (tick in 4..20) assertFalse(health.needsReopen(sample(tick)))
    }

    @Test fun pausesAndMissingVideoInputDoNotCauseReconnects() {
        for (tick in 0..8) assertFalse(health.needsReopen(sample(tick, rendered = 1, positionMs = 0)))
        for (tick in 9..16) assertFalse(health.needsReopen(sample(tick, rendered = 1, queued = 0)))
    }
}
