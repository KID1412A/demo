package com.local.agenttaskobserver

import android.content.Context
import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.mockito.Mockito
import org.junit.Test
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL

class PrivateMacTest {
    // Synthetic test vectors from Swift PrivateMacDiscovery, never from an installed Mac.
    private val key = "observer-link-unit-fixture"
    private val address = "http://192.0.2.7:17865"
    private val record = "NaqUKAPSQ9mm9KrDaAg4Y0b4YiGpvV1Wg2JOtH6h2Nn8c5re6blUySvejfZGGLhnaKY0tQ==".toByteArray()

    private fun preferences(): Pair<Context, SharedPreferences> {
        val context = Mockito.mock(Context::class.java)
        val prefs = Mockito.mock(SharedPreferences::class.java)
        Mockito.`when`(context.getSharedPreferences("ato_android_prefs", Context.MODE_PRIVATE)).thenReturn(prefs)
        Mockito.`when`(prefs.getString("active_mode", "private")).thenReturn("private")
        Mockito.`when`(prefs.getString("url_private", null)).thenReturn(address)
        Mockito.`when`(prefs.getString("token_private", "")).thenReturn(key)
        return context to prefs
    }

    @Test fun lateSearchCannotOverwriteAModeSwitchOrNewPairing() {
        val (context, prefs) = preferences()
        val original = ConfigStore.endpoint(context)
        val next = "http://192.0.2.20:17865"
        Mockito.`when`(prefs.getString("url_private", null)).thenReturn("http://192.0.2.5:17865")
        assertFalse(ConfigStore.rememberPrivate(context, original, next))
        Mockito.`when`(prefs.getString("url_private", null)).thenReturn(address)
        Mockito.`when`(prefs.getString("token_private", "")).thenReturn("other-device")
        assertFalse(ConfigStore.rememberPrivate(context, original, next))
        Mockito.`when`(prefs.getString("active_mode", "private")).thenReturn("usb")
        assertFalse(ConfigStore.rememberPrivate(context, original, next))
        Mockito.verify(prefs, Mockito.never()).edit()
    }

    @Test fun keepsOnlyFourDistinctVerifiedEndpointsAndDoesNotRewriteCredentials() {
        val (context, prefs) = preferences()
        val editor = Mockito.mock(SharedPreferences.Editor::class.java, Mockito.RETURNS_SELF)
        Mockito.`when`(prefs.edit()).thenReturn(editor)
        val history = (1..4).map { "http://192.0.2.$it:17865" }
        Mockito.`when`(prefs.getString("verified_private_urls", null)).thenReturn(history.joinToString(","))
        assertTrue(ConfigStore.rememberPrivate(context, ConfigStore.endpoint(context), address))
        Mockito.verify(editor).putString("url_private", address)
        Mockito.verify(editor).putString("verified_private_urls", (listOf(address) + history.take(3)).joinToString(","))
        Mockito.verify(editor).apply()
        Mockito.verifyNoMoreInteractions(editor)
    }

    @Test fun normalizesManualIPv4WithoutChangingVpnAddress() {
        assertEquals(address, PrivateMac.address(" 192.0.2.7 "))
        assertEquals(address, PrivateMac.address("$address/"))
        assertEquals("http://11.3.0.2:9999", PrivateMac.address("11.3.0.2:9999"))
    }

    @Test fun rejectsInvalidOrAmbiguousTargets() {
        for (raw in listOf("", "host", "192.0.2", "0.0.0.0", "127.0.0.1", "256.1.1.1", "010.2.3.4",
                "169.254.1.1", "224.0.0.251", "192.0.2.7:0", "192.0.2.7:65536", "$address/path", "$address?x=1")) {
            assertNull(raw, PrivateMac.address(raw))
        }
    }

    @Test fun readsSwiftBonjourRecordIncludingVpnFallback() {
        assertEquals(listOf(address, "http://11.3.0.2:17865"), PrivateMac.candidates(record, key))
    }

    @Test fun ignoresUnpairedOrDamagedBonjourRecords() {
        assertTrue(PrivateMac.candidates(record, "another-device").isEmpty())
        assertTrue(PrivateMac.candidates(record.copyOf().apply { this[15] = 65 }, key).isEmpty())
        assertTrue(PrivateMac.candidates(ByteArray(300), key).isEmpty())
        assertTrue(PrivateMac.candidates(ByteArray(48), key).isEmpty())
    }

    @Test fun matchesSwiftProofForTheSameIpPortAndChallenge() {
        val nonce = "01".repeat(16)
        val proof = "8mAcJ269RfXex1vubzuUoa5oDM4AR5xsL5495m3kzIU="
        assertEquals(proof, String(PrivateMac.expectedProof(address, key, nonce)))
        assertNotEquals(proof, String(PrivateMac.expectedProof(address, key, "02".repeat(16))))
        assertNotEquals(proof, String(PrivateMac.expectedProof("http://192.0.2.7:9999", key, nonce)))
    }

    private class Reply(url: URL, val code: Int, val bytes: ByteArray) : HttpURLConnection(url) {
        var closed = false
        override fun connect() = Unit
        override fun disconnect() { closed = true }
        override fun usingProxy() = false
        override fun getContentLength() = bytes.size
        override fun getResponseCode() = code
        override fun getInputStream() = ByteArrayInputStream(bytes)
    }

    private fun verified(url: URL): HttpURLConnection {
        assertEquals("/api/identity", url.path)
        val nonce = url.query.removePrefix("nonce=")
        assertTrue(nonce.matches(Regex("[0-9a-f]{32}")))
        assertFalse(url.toString().contains(key))
        return Reply(url, 200, PrivateMac.expectedProof(address, key, nonce))
    }

    @Test fun authenticatedSnapshotIsRequiredBeforeAcceptingANewAddress() {
        assertNull(PrivateMac.checkDashboard(address, key, ::verified) { 200 to "{\"tasks\":[]}" })
        assertNotNull(PrivateMac.checkDashboard(address, key, ::verified) { 200 to "{}" })
        assertNotNull(PrivateMac.checkDashboard(address, key, ::verified) { 401 to "" })
    }

    @Test fun untrustedHostsNeverReceiveTheAuthenticatedRequest() {
        for (code in listOf(200, 302, 401, 404)) {
            val reply = Reply(URL(address), code, ByteArray(44))
            val error = PrivateMac.checkDashboard(address, key, { reply }) { error("unexpected authenticated request") }
            assertNotNull(error)
            assertTrue(reply.closed)
            assertFalse(reply.instanceFollowRedirects)
            assertNull(reply.getRequestProperty("Authorization"))
        }
    }

    @Test fun proofForAnotherIPOrTimeoutKeepsTheConnectionUnverified() {
        var requests = 0
        val other = PrivateMac.checkDashboard("http://192.0.2.8:17865", key, ::verified) { requests++; 200 to "{}" }
        val timeout = PrivateMac.checkDashboard(address, key, { throw SocketTimeoutException() }) { requests++; 200 to "{}" }
        assertNotNull(other)
        assertNotNull(timeout)
        assertEquals(0, requests)
    }
}
