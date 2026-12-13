package com.henrydashwood.magpie

import android.content.ActivityNotFoundException
import android.content.Intent
import androidx.compose.foundation.layout.Row
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.core.content.IntentCompat
import com.henrydashwood.magpie.data.ContentKind
import com.henrydashwood.magpie.data.SampleLibrary
import com.henrydashwood.magpie.ui.MagpieTheme
import com.henrydashwood.magpie.ui.ReaderToolbarActions
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

class ReaderToolbarTest {
    @get:Rule val compose = createComposeRule()
    private val article = SampleLibrary().items.first { it.kind == ContentKind.Article }

    @Test fun originalAndShareUseTheSameLinkForArticlesAndEpisodes() {
        val item = mutableStateOf(article.copy(originalUrl = "https://example.org/story?part=2"))
        val launched = mutableListOf<Intent>()
        compose.setContent {
            MagpieTheme { Row { ReaderToolbarActions(item.value, false, false, {}, {}, launched::add) } }
        }
        for (kind in ContentKind.entries) {
            compose.runOnIdle { item.value = item.value.copy(kind = kind) }
            compose.onNodeWithContentDescription("Share article").performClick()
            compose.onNodeWithText("Open the original").performClick()
            compose.runOnIdle {
                assertEquals(Intent.ACTION_VIEW, launched.last().action)
                assertEquals(item.value.originalUrl, launched.last().dataString)
            }
            compose.onNodeWithContentDescription("Share article").performClick()
            compose.onNodeWithText("Share link").performClick()
            compose.runOnIdle {
                val chooser = launched.last()
                assertEquals(Intent.ACTION_CHOOSER, chooser.action)
                val share = checkNotNull(IntentCompat.getParcelableExtra(chooser, Intent.EXTRA_INTENT, Intent::class.java))
                assertEquals(Intent.ACTION_SEND, share.action)
                assertEquals("text/plain", share.type)
                assertEquals(item.value.originalUrl, share.getStringExtra(Intent.EXTRA_TEXT))
                assertEquals(item.value.title, share.getStringExtra(Intent.EXTRA_SUBJECT))
            }
        }
    }

    @Test fun anArticleWithoutAWebPageShowsNeitherOriginalNorShareAndOpensConversation() {
        val playing = mutableStateOf(false)
        val searching = mutableStateOf(false)
        var shared: Intent? = null
        var asked = false
        compose.setContent {
            MagpieTheme { Row {
                ReaderToolbarActions(article, playing.value, searching.value, { playing.value = !playing.value },
                    { searching.value = !searching.value }, { shared = it }, onAsk = { asked = true })
            } }
        }
        compose.onNodeWithContentDescription("Listen").performClick()
        compose.onNodeWithContentDescription("Pause").assertIsDisplayed()
        // As on iOS, both need a web page.
        compose.onNodeWithContentDescription("Open the original").assertDoesNotExist()
        compose.onNodeWithContentDescription("Share article").assertDoesNotExist()
        compose.runOnIdle { assertNull(shared) }
        compose.onNodeWithContentDescription("Find in this page").performClick()
        compose.onNodeWithContentDescription("Close search").assertIsDisplayed()
        compose.onNodeWithContentDescription("Ask Magpie").performClick()
        compose.runOnIdle { assertTrue(asked) }
        compose.onNodeWithContentDescription("Ask Magpie").assertIsDisplayed()
    }

    @Test fun unavailableBrowserHasAnActionableErrorAndUnsafeLinksAreDisabled() {
        val item = mutableStateOf(article.copy(originalUrl = "https://example.org/story"))
        compose.setContent {
            MagpieTheme { Row { ReaderToolbarActions(item.value, false, false, {}, {}, { throw ActivityNotFoundException() }) } }
        }
        compose.onNodeWithContentDescription("Share article").performClick()
        compose.onNodeWithText("Open the original").performClick()
        compose.onNodeWithText("No app is available to open this action.").assertIsDisplayed()
        compose.onNodeWithText("Close").performClick()
        compose.runOnIdle { item.value = article.copy(originalUrl = "file:///private/story") }
        compose.onNodeWithContentDescription("Open the original").assertDoesNotExist()
    }
}
