package com.henrydashwood.magpie.sharing

import org.junit.Assert.*
import org.junit.Test

class SharedArticlesTest {
    @Test fun pdfLinksPreserveSignedQueriesAndBypassPageHtml() {
        val input = SharedArticles.parse("https://example.com/Study.PDF?signature=secret#page=2", html = "<p>Browser PDF viewer</p>")
        assertEquals("pdf", input.contentFormat)
        assertNull(input.html)
        assertEquals("https://example.com/Study.PDF?signature=secret#page=2", input.pending().url)
        assertEquals("pdf", input.pending().contentFormat)
        assertNull("A PDF has no article opening to preview", input.preview)
        assertEquals("page", SharedArticles.parse("https://example.com/article").contentFormat)
    }
    @Test fun pdfSheetNamesTheFileAndItsSite() {
        assertEquals("2205.14135v2.pdf", pdfFileName("https://arxiv.org/pdf/2205.14135v2.pdf"))
        assertEquals("Annual report.pdf", pdfFileName("https://www.example.com/files/Annual%20report.pdf?x=1"))
        assertEquals("PDF document", pdfFileName("https://example.com/"))
        assertEquals("PDF from arxiv.org", pdfSource("https://arxiv.org/pdf/2205.14135v2.pdf"))
        assertEquals("PDF from example.com", pdfSource("https://www.example.com/a.pdf"))
    }

    @Test fun acceptsExactLinksAndExtractsOneLinkFromBrowserText() {
        assertEquals("https://example.com/story?q=one#part", SharedArticles.parse(" https://example.com/story?q=one#part ").url)
        assertEquals("https://example.com/story", SharedArticles.parse("Read this: (https://example.com/story).").url)
        assertEquals("https://example.com/wiki/Foo_(bar)", SharedArticles.parse("Read https://example.com/wiki/Foo_(bar)").url)
        assertEquals("http://example.com", SharedArticles.parse("http://example.com").url)
    }
    @Test fun rejectsAmbiguousOrUnsafeShares() {
        listOf("https://one.example https://two.example", "content://secret/file", "file:///private", "javascript:alert(1)",
            "https://user:password@example.com", "No link here").forEach { assertTrue(it, runCatching { SharedArticles.parse(it) }.isFailure) }
        assertEquals("https://example.com", SharedArticles.parse("https://example.com https://example.com").url)
    }
    @Test fun boundsHtmlByUtf8BytesAndDoesNotTruncateItSilently() {
        assertTrue(runCatching { SharedArticles.parse("https://example.com", html = "é".repeat(1_000_001)) }.isFailure)
        assertTrue(runCatching { SharedArticles.parse("x".repeat(2_000_001)) }.isFailure)
    }
    @Test fun preparedBrowserArticlesHaveRoomForEmbeddedImages() {
        val html = "<article><p>Opening.</p><img src=\"data:image/png;base64,${"A".repeat(2_100_000)}\"></article>"
        val url = "https://example.com/story"
        assertTrue(runCatching { SharedArticles.parse(url, html = html) }.isFailure)
        val capture = SharedArticles.parse(url, html = html, contentFormat = "article")
        assertEquals("Opening.", capture.preview)
        assertEquals("article", capture.pending().contentFormat)
        assertEquals(html, capture.pending().html)
    }
    @Test fun sharedHtmlPreviewIsPlainTextAndRetainsPayloadForBackendSanitization() {
        val html = "<script>bad()</script><style>hidden</style><form>private input</form><article><p>Hello <b>world</b>.</p></article>"
        val input = SharedArticles.parse("https://example.com", "T".repeat(600), html)
        assertEquals("Hello world.", input.preview); assertEquals(500, input.title!!.length)
        assertEquals(html, input.html); assertEquals("page", input.contentFormat)
        assertTrue(input.pending().replaceExisting)
        assertEquals(html, input.pending().html)
    }
    @Test fun browserAllowsOnlyCredentialFreeSecureWebUrls() {
        assertTrue(captureWebUrl("https://example.com/article"))
        listOf("http://example.com", "file:///secret", "intent://app", "javascript:void(0)", "https://user@example.com").forEach { assertFalse(captureWebUrl(it)) }
    }
    @Test fun websiteSignInAddressesAreSecureAndForgiving() {
        assertEquals("https://nytimes.com", websiteAddress(" nytimes.com "))
        assertEquals("https://www.ft.com/content/1", websiteAddress("https://www.ft.com/content/1"))
        listOf("", "not a site", "http://example.com", "javascript:alert(1)", "https://user@example.com").forEach { assertNull(it, websiteAddress(it)) }
        assertEquals("https://www.ft.com", websiteHome("https://www.ft.com/content/1?x=1"))
    }
}
