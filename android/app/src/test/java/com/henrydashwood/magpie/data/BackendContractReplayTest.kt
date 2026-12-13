package com.henrydashwood.magpie.data

import com.henrydashwood.magpie.voice.HttpVoiceApi
import com.henrydashwood.magpie.voice.VoiceAction
import com.henrydashwood.magpie.voice.VoiceEvent
import com.henrydashwood.magpie.voice.VoiceRequest
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeNotNull
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/**
 * Replays live backend exchanges exported by `backend/tests/test_current_client_contract.py`
 * through the real Android HTTP clients (`HttpLibraryApi` and `HttpVoiceApi`) on the JVM.
 *
 * Skips cleanly when `MAGPIE_CURRENT_CONTRACT_EXCHANGES` is unset so standalone Android unit tests
 * keep working without Python; `make backend-compatibility-android` supplies the live file.
 */
class BackendContractReplayTest {
    private class ReplayConnection(
        url: URL,
        private val expectedMethod: String,
        private val expectedPath: String,
        private val expectedRequest: JSONObject?,
        private val status: Int,
        private val payload: String,
        private val exchangeName: String,
    ) : HttpURLConnection(url) {
        val body = ByteArrayOutputStream()
        var closed = false

        override fun connect() {}
        override fun disconnect() {
            closed = true
        }
        override fun usingProxy() = false
        override fun getOutputStream() = body
        override fun getInputStream() = payload.byteInputStream()
        override fun getErrorStream() = inputStream
        override fun getResponseCode(): Int {
            assertEquals("HTTP method changed: $exchangeName", expectedMethod, requestMethod)
            val actualPath = url.path + (url.query?.let { "?$it" } ?: "")
            assertEquals("Path changed: $exchangeName", expectedPath, actualPath)
            assertFalse("Authorization must never follow redirects: $exchangeName", instanceFollowRedirects)
            assertEquals("Bearer contract-test", getRequestProperty("Authorization"))
            val rawBody = body.toString(Charsets.UTF_8.name())
            if (expectedRequest != null) {
                val actual = JSONObject(rawBody)
                assertJsonMatches(exchangeName, expectedRequest, actual)
            } else {
                assertTrue("Unexpected request body for $exchangeName: $rawBody", rawBody.isEmpty())
            }
            return status
        }
    }

    @Test
    fun replaysLiveBackendExchangesThroughCurrentAndroidClients() = runBlocking {
        val path = System.getenv("MAGPIE_CURRENT_CONTRACT_EXCHANGES")
        assumeNotNull("MAGPIE_CURRENT_CONTRACT_EXCHANGES not set", path)
        val file = File(checkNotNull(path))
        assertTrue("Contract exchange file missing: ${file.path}", file.isFile)

        val entries = JSONArray(file.readText(Charsets.UTF_8))
        var podcastRevision: String? = null
        var articleRevision: String? = null
        var articleTextVersion: String? = null
        var articleContentId: Int? = null
        var checked = 0

        for (index in 0 until entries.length()) {
            val row = entries.getJSONObject(index)
            val name = row.getString("name")
            val method = row.getString("method")
            val exchangePath = row.getString("path")
            val expectedBody = if (row.isNull("request")) null else row.getJSONObject("request")
            val status = row.getInt("status")
            val response = row.getString("response")

            val connections = mutableListOf<ReplayConnection>()
            val connector: (URL) -> HttpURLConnection = { url ->
                ReplayConnection(url, method, exchangePath, expectedBody, status, response, name)
                    .also { connections += it }
            }
            val api = HttpLibraryApi("https://compatibility.invalid", connect = connector)
            val voiceApi = HttpVoiceApi("https://compatibility.invalid", connect = connector)

            when (name) {
                "me" -> {
                    assertTrue(api.userId("contract-test").isNotBlank())
                    assertTrue(api.aiConsent("contract-test"))
                }
                "feeds" -> {
                    val feeds = api.feeds("contract-test")
                    assertEquals("101", feeds.firstOrNull()?.id)
                }
                "episodes" -> {
                    // Swift hits /feeds/101/episodes; Android sends limit=50&q= (checked in episodesQuery).
                    continue
                }
                "episodesQuery" -> {
                    val episodes = api.episodes("contract-test", "101", "")
                    assertEquals(2, episodes.size)
                }
                "recent" -> {
                    val latest = api.latest("contract-test")
                    assertEquals(2, latest.size)
                }
                "saved" -> {
                    api.saved("contract-test")
                }
                "episode" -> {
                    val episode = api.episode("contract-test", 201)
                    assertEquals("https://cdn.example.com/201.mp3", episode.audioUrl)
                    assertNotNull(episode.publishedAt)
                    assertEquals(64, episode.progressRevision?.length)
                    podcastRevision = episode.progressRevision
                }
                "podcastProgress" -> {
                    val expectedRev = checkNotNull(podcastRevision) { "Missing podcast revision" }
                    val receipt = api.podcastProgress(
                        "contract-test",
                        201,
                        PodcastProgressReport(expectedRev, 45.5, false, "contract-podcast-progress-1"),
                    )
                    assertEquals(45.5, receipt.episode.positionSeconds, 0.001)
                    assertFalse(receipt.changedSinceAcceptance)
                }
                "text" -> {
                    val text = api.text("contract-test", 202, null)
                    assertTrue(text.text.startsWith("An article available offline."))
                    val progress = checkNotNull(text.articleProgress) { "Missing article_progress on GET /text" }
                    assertEquals(64, progress.revision.length)
                    assertEquals(64, progress.textVersion.length)
                    articleRevision = progress.revision
                    articleTextVersion = progress.textVersion
                    articleContentId = progress.contentId
                }
                "articlePlayback" -> {
                    val playback = checkNotNull(api.articlePlayback("contract-test", 202)) {
                        "Missing article playback snapshot"
                    }
                    assertEquals(202, playback.episode.id)
                    assertEquals(articleRevision, playback.progress.revision)
                }
                "articleProgress" -> {
                    val expectedRev = checkNotNull(articleRevision) { "Missing article revision" }
                    val textVersion = checkNotNull(articleTextVersion) { "Missing text version" }
                    val receipt = api.articleProgress(
                        "contract-test",
                        202,
                        ArticleProgressReport(
                            expectedRev,
                            textVersion,
                            articleContentId,
                            30,
                            false,
                            "contract-article-progress-1",
                        ),
                    )
                    assertEquals(30, receipt.progress.bookmark?.offsetUtf16)
                    assertFalse(receipt.changedSinceAcceptance)
                }
                "search" -> {
                    val results = api.search("contract-test", "Vienna")
                    assertEquals(201, results.firstOrNull()?.id)
                }
                "libraryActionDismiss" -> {
                    val receipt = voiceApi.libraryAction("contract-test", "dismiss", 201, "contract-dismiss-1")
                    assertEquals(VoiceAction.Dismiss, receipt.action)
                }
                "libraryActionRestore" -> {
                    val receipt = voiceApi.libraryAction("contract-test", "restore", 201, "contract-restore-1")
                    assertEquals(VoiceAction.Restore, receipt.action)
                }
                "playedState" -> {
                    api.played("contract-test", 201, true)
                }
                "restoreState" -> {
                    // Android restores via POST /actions (checked in libraryActionRestore).
                    continue
                }
                "newsletterAddress" -> {
                    val address = api.newsletterAddress("contract-test")
                    assertTrue(address.address.endsWith("@inbox.example.com"))
                }
                "pendingNewsletters" -> {
                    api.pendingNewsletters("contract-test")
                }
                "consent" -> {
                    assertTrue(api.setAIConsent("contract-test", true))
                }
                "clearLatest" -> {
                    api.clearLatest("contract-test")
                }
                "unsubscribe" -> {
                    api.changeSources("contract-test", "101", null, SourceChange.Unsubscribe)
                }
                "stream" -> {
                    val events = voiceApi.events(
                        "contract-test",
                        VoiceRequest("which show", requestId = "contract-stream-1"),
                    ).toList()
                    assertTrue("Streamed speech delta missing", events.any { it is VoiceEvent.Delta })
                    val results = events.filterIsInstance<VoiceEvent.Result>()
                    assertEquals("Stream must contain one final result", 1, results.size)
                    assertTrue("Streamed question lost", results[0].response.expectsReply)
                }
                else -> throw AssertionError("Untested current contract exchange: $name")
            }

            assertTrue("Connection must have been exercised and closed for $name", connections.isNotEmpty() && connections.all { it.closed })
            checked++
        }

        assertTrue("Expected at least 18 Android contract exchanges, checked $checked", checked >= 18)
    }

    private companion object {
        private val IGNORED_REQUEST_KEYS = setOf("country", "timezone")

        fun assertJsonMatches(exchangeName: String, expected: JSONObject, actual: JSONObject) {
            val expectedMap = normalize(expected)
            val actualMap = normalize(actual)
            assertEquals("Request JSON changed for $exchangeName", expectedMap, actualMap)
        }

        private fun normalize(obj: JSONObject): Map<String, Any?> {
            val result = linkedMapOf<String, Any?>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                if (key in IGNORED_REQUEST_KEYS || obj.isNull(key)) continue
                result[key] = normalizeValue(obj.get(key))
            }
            return result
        }

        private fun normalizeValue(value: Any?): Any? = when (value) {
            is JSONObject -> normalize(value)
            is JSONArray -> (0 until value.length()).map { normalizeValue(value.get(it)) }
            is Int -> value.toLong()
            is Float -> value.toDouble()
            else -> value
        }
    }
}
