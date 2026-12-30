package com.example.castlite

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CastDeviceManagerTest {
    @Test
    fun matchesRouteNameValidatesExpectedDeviceStrictly() {
        assertTrue(CastDeviceManager.matchesRouteName("TV Sala", "TV Sala"))
        assertTrue(CastDeviceManager.matchesRouteName("  TV Sala ", "tv sala"))
        assertFalse(CastDeviceManager.matchesRouteName("TV Sala", "TV Quarto"))
        assertFalse(CastDeviceManager.matchesRouteName("TV Sala", null))
        assertFalse(CastDeviceManager.matchesRouteName("TV Sala", "   "))
    }
}
