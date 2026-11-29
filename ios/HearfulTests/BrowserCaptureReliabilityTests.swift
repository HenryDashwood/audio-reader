import Foundation
import Testing
import WebKit

@MainActor
private final class ReliabilityPageLoader: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?

    func load(_ html: String, into view: WKWebView, url: URL) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            view.navigationDelegate = self
            view.loadHTMLString(html, baseURL: url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        continuation?.resume()
        continuation = nil
    }
}

@Suite("Browser capture reliability", .serialized)
@MainActor
struct BrowserCaptureReliabilityTests {
    private func resource(_ name: String, extension suffix: String = "html") throws -> String {
        let bundle = Bundle(for: ReliabilityPageLoader.self)
        let url = try #require(bundle.url(forResource: name, withExtension: suffix))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func script() throws -> String {
        let plugins = try #require(Bundle.main.builtInPlugInsURL)
        return try String(contentsOf: plugins.appending(path: "HearfulShare.appex/CapturePage.js"), encoding: .utf8)
    }

    private func capture(_ html: String, url: String, setup: String = "") async throws -> [String: String] {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let loader = ReliabilityPageLoader()
        await loader.load(html, into: view, url: try #require(URL(string: url)))
        let result = try await view.callAsyncJavaScript(
            script() + "\n" + setup + "\nreturn await new Promise(resolve => ExtensionPreprocessingJS.run({completionFunction: resolve}));",
            arguments: [:], in: nil, contentWorld: .page)
        return try #require(result as? [String: String])
    }

    @Test func sharedCapturePolicyCorpus() async throws {
        let cases = try #require(JSONSerialization.jsonObject(with: Data(resource("capture-policy-cases", extension: "json").utf8)) as? [[String: Any]])
        for item in cases {
            let name = try #require(item["name"] as? String)
            let html = try #require(item["html"] as? String)
            let url = try #require(item["url"] as? String)
            if let status = item["httpStatus"] as? Int {
                let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
                let loader = ReliabilityPageLoader()
                await loader.load(html, into: view, url: try #require(URL(string: url)))
                let result = try await view.callAsyncJavaScript(script() + "\nreturn MagpieCapturePolicy.navigationRetry(document, \(status));",
                    arguments: [:], in: nil, contentWorld: .page)
                #expect(result as? String == item["retry"] as? String, "\(name)")
            } else {
                let result = try await capture(html, url: url)
                #expect(result["status"] == item["status"] as? String, "\(name)")
                if let reason = item["reason"] as? String { #expect(result["captureFailure"] == reason, "\(name)") }
                for text in item["contains"] as? [String] ?? [] { #expect(result["html"]?.contains(text) == true, "\(name): \(text)") }
                for text in item["excludes"] as? [String] ?? [] { #expect(result["html"]?.contains(text) == false, "\(name): \(text)") }
                if result["status"] != "captured" { #expect(result["html"] == "", "\(name)") }
            }
        }
    }

    @Test func splitPublisherRetainsBothSectionsImagesAndCaptions() async throws {
        let result = try await capture(resource("canary-split"), url: "https://www.canarymedia.com/articles/geothermal/dig-energy-novel-geothermal-drilling-tech")
        let html = try #require(result["html"])
        #expect(result["contentFormat"] == "article")
        #expect(result["title"] == "A better geothermal drill")
        #expect(html.components(separatedBy: "<img").count - 1 == 2)
        var previous = html.startIndex
        for section in ["Opening", "Continuation"] {
            for index in 0..<8 {
                let range = try #require(html.range(of: "\(section) paragraph \(index)"))
                #expect(range.lowerBound >= previous)
                previous = range.upperBound
            }
        }
        #expect(html.contains("https://www.canarymedia.com/first.jpg"))
        #expect(html.contains("https://www.canarymedia.com/second.jpg"))
        #expect(html.contains("First photograph caption."))
        #expect(html.contains("Second photograph caption."))
        #expect(html.contains("How the equipment works"))
        #expect(html.contains("<li>A useful list item</li>"))
        #expect(!html.contains("Unrelated"))
        #expect(!html.contains("Newsletter"))
        #expect(!html.contains("Author biography"))
    }

    @Test func splitSemanticArticleRetainsEveryParagraphImageAndCaption() async throws {
        let result = try await capture(resource("split-semantic-article"), url: "https://unfamiliar.example/river-survey")
        let html = try #require(result["html"])
        #expect(result["contentFormat"] == "article")
        #expect(result["title"] == "A river survey across the seasons")
        var previous = html.startIndex
        for (section, count) in [("Opening", 5), ("Middle", 7), ("Closing", 4)] {
            for index in 0..<count {
                let phrase = "\(section) paragraph \(index)"
                let range = try #require(html.range(of: phrase))
                #expect(range.lowerBound >= previous)
                #expect(html.components(separatedBy: phrase).count == 2)
                previous = range.upperBound
            }
        }
        #expect(html.components(separatedBy: "<img").count - 1 == 1)
        #expect(html.contains("https://images.example/river.jpg"))
        #expect(html.contains("The survey site in autumn."))
        #expect(html.contains("Remaining questions"))
        #expect(html.contains("https://reports.example/study"))
        #expect(!html.contains("external"))
        #expect(!html.contains("Unrelated sidebar"))
        #expect(!html.contains("Publication footer"))
        #expect(!html.contains("Unrelated recommendation"))
        #expect(!html.contains("Publication navigation"))
        #expect(!html.contains("unrelated.jpg"))
    }

    @Test func mediaWikiCollapsedSectionsCaptureTheFullBodyWithoutChangingThePage() async throws {
        let result = try await capture(resource("mediawiki-collapsed-sections"), url: "https://public-wiki.example/wiki/River_survey", setup: """
            var originalPage = document.documentElement.outerHTML;
            var originalRun = ExtensionPreprocessingJS.run;
            ExtensionPreprocessingJS.run = function (args) {
                originalRun.call(this, {completionFunction: function (result) {
                    result.originalPageUnchanged = String(document.documentElement.outerHTML === originalPage);
                    args.completionFunction(result);
                }});
            };
            """)
        let html = try #require(result["html"])
        #expect(result["contentFormat"] == "article")
        #expect(result["title"] == "River survey")
        #expect(result["originalPageUnchanged"] == "true")
        var previous = html.startIndex
        for section in ["Lead", "Background", "Nested findings", "Conclusion"] {
            for index in 0..<3 {
                let phrase = "\(section) paragraph \(index)"
                let range = try #require(html.range(of: phrase))
                #expect(range.lowerBound >= previous)
                #expect(html.components(separatedBy: phrase).count == 2)
                previous = range.upperBound
            }
        }
        #expect(html.contains("survey.jpg"))
        #expect(html.contains("The river survey site."))
        #expect(html.contains("A retained observation."))
        for excluded in ["INDEPENDENT HIDDEN SECRET", "MENU SECRET", "ARTICLE CONTENTS CONTROL", "UNRELATED WIKI NAVIGATION", "EDIT ARTICLE CONTROL"] {
            #expect(!html.contains(excluded))
        }
    }

    @Test func shortGallerySurvivesWithoutSponsorOrFooter() async throws {
        let result = try await capture(resource("short-gallery"), url: "https://simonwillison.net/2026/Sep/12/sighting-399708714/")
        let html = try #require(result["html"])
        #expect(result["contentFormat"] == "article")
        #expect(html.components(separatedBy: "<img").count - 1 == 2)
        #expect(html.contains("waterfront walkway"))
        #expect(html.contains("whole pier to themselves"))
        #expect(!html.contains("Sponsored"))
        #expect(!html.contains("Posted yesterday"))
    }

    @Test func chartsReachBackendWithCaptionsAndDescriptions() async throws {
        let result = try await capture(resource("inline-charts"), url: "https://example.com/charts")
        let html = try #require(result["html"])
        #expect(html.components(separatedBy: "<svg").count - 1 == 4)
        #expect(html.contains("Benchmark chart 3"))
        #expect(html.contains("Caption 3"))
        #expect(html.contains("final conclusion"))
    }

    @Test func markdownPostRetainsOrderedTextAndLargeInlineImages() async throws {
        let url = "https://vitalik.eth.limo/general/2026/11/28/contra_scott_on_sura.html"
        let result = try await capture(resource("markdown-post"), url: url, setup: """
            const canvas = document.createElement('canvas');
            canvas.width = 480;
            canvas.height = 400;
            const context = canvas.getContext('2d');
            const pixels = context.createImageData(canvas.width, canvas.height);
            let state = 2026;
            for (let i = 0; i < pixels.data.length; i++) {
                state = Math.imul(1664525, state) + 1013904223 | 0;
                pixels.data[i] = i % 4 === 3 ? 255 : state >>> 24;
            }
            context.putImageData(pixels, 0, 0);
            const image = document.querySelector('#doc img');
            image.src = canvas.toDataURL('image/png');
            image.after(image.cloneNode(), image.cloneNode());
            """)
        let html = try #require(result["html"])
        #expect(result["status"] == "captured")
        #expect(result["title"] == "A field survey in six parts")
        #expect(result["preview"] == "Opening note.")
        #expect(html.utf8.count > 2_000_000)
        #expect(html.components(separatedBy: "data:image/png;base64,").count == 4)
        var previous = html.startIndex
        for text in ["Opening note.", "The survey site", "Caption beside the first reading.", "The equipment",
                     "Calibrate the meter.", "Record the reading.", "The western bank", "A short quotation.",
                     "<h2>The eastern bank</h2>", "Seasonal changes", "Final observations", "Closing note.", "Postscript."] {
            let range = try #require(html.range(of: text, range: previous..<html.endIndex))
            previous = range.upperBound
            #expect(html.components(separatedBy: text).count == 2, "Expected one occurrence of \(text)")
        }
        #expect(html.contains("alt=\"Meter screen\""))
        for excluded in ["Dark Mode Toggle", "See all posts", "Private draft note.", "Unrelated page sidebar."] {
            #expect(!html.contains(excluded))
        }
        let view = WKWebView()
        let loader = ReliabilityPageLoader()
        await loader.load(html, into: view, url: try #require(URL(string: url)))
        let loaded = try await view.evaluateJavaScript("Array.from(document.images, image => image.naturalWidth)")
        #expect(loaded as? [Int] == [480, 480, 480])
    }

    @Test func uncertainKnownLayoutSavesOnlyTheLink() async throws {
        let raw = try resource("short-gallery").replacingOccurrences(of: "class=\"beat-content\"", with: "class=\"unknown\"")
        let result = try await capture(raw, url: "https://simonwillison.net/2026/Sep/12/sighting-399708714/")
        #expect(result["html"] == "")
        #expect(result["contentFormat"] == nil)
    }

    @Test func substackBrowserParameterDoesNotDiscardCapturedText() async throws {
        for host in ["www.razibkhan.com", "writer.substack.com", "www.astralcodexten.com", "custom-publication.example"] {
            let canonical = "https://\(host)/p/story"
            let raw = try resource("inline-charts").replacingOccurrences(of: "https://example.com/charts", with: canonical)
                .replacingOccurrences(of: "</head>", with: #"<script type="text/plain" src="https://substackcdn.com/bundle/static/js/main.js"></script></head>"#)
            for query in ["open=false", "triedRedirect=true", "utm_campaign=posts-open-in-app&triedRedirect=true",
                          "open=false&triedRedirect=true&utm_source=share", "triedRedirect=true&triedRedirect=true&open=false",
                          // A link from one of Substack's emails, as shared from Safari.
                          "utm_source=post-email-title&publication_id=747616&post_id=223136646&utm_campaign=email-post-title"
                              + "&isFreemail=true&r=3o9&triedRedirect=true&utm_medium=email"] {
                let url = canonical + "?" + query
                let result = try await capture(raw, url: url)
                #expect(result["url"] == url)
                #expect(result["contentFormat"] == "article")
                #expect(result["html"]?.contains("final conclusion") == true)
                #expect(result["html"]?.contains("href=\"\(url.replacingOccurrences(of: "&", with: "&amp;"))\"") == true)
            }
            for address in [canonical + "?open=false&page=2", canonical + "?open=true",
                            canonical + "?triedRedirect=true&page=2", canonical + "?triedRedirect=false",
                            canonical + "?triedRedirect=true&triedRedirect=false",
                            canonical + "?post_id=223136646&page=2", canonical + "?post_id=story",
                            canonical + "?isFreemail=maybe", canonical + "?r=not/a-code",
                            "https://\(host)/p/different?open=false", "https://other.substack.com/p/story?open=false"] {
                let rejected = try await capture(raw, url: address)
                #expect(rejected["html"] == "")
                #expect(rejected["captureFailure"] == "page-identity")
            }
        }
        let other = try resource("inline-charts")
        let rejected = try await capture(other, url: "https://example.com/charts?open=false")
        #expect(rejected["html"] == "")
        let otherRedirect = try await capture(other, url: "https://example.com/charts?triedRedirect=true")
        #expect(otherRedirect["html"] == "")
        // Substack's email parameters mean nothing to another site.
        let otherEmail = try await capture(other, url: "https://example.com/charts?post_id=1&r=abc")
        #expect(otherEmail["html"] == "")
        let mailchimp = try await capture(other, url: "https://example.com/charts?mc_cid=abc123&mc_eid=def456")
        #expect(mailchimp["contentFormat"] == "article")
    }

    @Test func customSubstackDetectionRequiresItsApplicationBundle() async throws {
        let canonical = "https://custom-publication.example/p/story"
        let raw = try resource("inline-charts").replacingOccurrences(of: "https://example.com/charts", with: canonical)
        for source in ["", "https://substackcdn.com.example/bundle/static/js/main.js",
                       "https://substackcdn.com/image/fetch/photo.jpg", "https://other.example/bundle/static/js/main.js"] {
            let marked = raw.replacingOccurrences(of: "</head>", with: "<script type='text/plain' src='\(source)'></script></head>")
            let result = try await capture(marked, url: canonical + "?triedRedirect=true")
            #expect(result["captureFailure"] == "page-identity")
        }
    }

    @Test func ghostMembershipGatesRequireSignInWithoutRejectingUnlockedArticles() async throws {
        let raw = try resource("inline-charts").replacingOccurrences(of: "</head>", with: "<meta name='generator' content='Ghost 6.70'></head>")
        for gate in ["<section class='single-cta'><a data-portal='signin' href='#/portal/signin'>Already have an account? Sign in</a></section>",
                     "<div class='gh-post-upgrade-cta'><a href='/signup/'>Subscribe</a></div>"] {
            let locked = raw.replacingOccurrences(of: "</body>", with: "<div class='single-content'>\(gate)</div></body>")
            let rejected = try await capture(locked, url: "https://example.com/charts")
            #expect(rejected["html"] == "")
            #expect(rejected["captureFailure"] == "website-sign-in")
            let unlocked = raw.replacingOccurrences(of: "</body>", with: "<div class='single-content' style='display:none'>\(gate)</div><nav><a data-portal='signin'>Sign in</a></nav></body>")
            let accepted = try await capture(unlocked, url: "https://example.com/charts")
            #expect(accepted["contentFormat"] == "article")
            #expect(accepted["html"]?.contains("final conclusion") == true)
        }
    }

    @Test func extractionCannotSilentlyDropSubstantialArticleParagraphs() async throws {
        let raw = try resource("inline-charts")
        let result = try await capture(raw, url: "https://example.com/charts", setup: """
            var first = document.querySelector('article p').outerHTML;
            Readability.prototype.parse = function () { return {content:first, title:document.title, length:500, textContent:first}; };
            """)
        #expect(result["html"] == "")
        #expect(result["contentFormat"] == nil)
    }

    @Test func aSidebarInsideTheArticleIsNotEvidenceOfMissingBodyText() async throws {
        let raw = try resource("article-with-sidebar")
        let result = try await capture(raw, url: "https://example.com/article-with-sidebar")
        let html = try #require(result["html"])
        #expect(result["contentFormat"] == "article")
        #expect(html.contains("Opening body paragraph"))
        #expect(html.contains("Closing body paragraph"))
        #expect(!html.contains("Promoted podcast"))
        let truncated = try await capture(raw, url: "https://example.com/article-with-sidebar", setup: """
            var first = document.querySelector('.td-post-content p').outerHTML;
            Readability.prototype.parse = function () { return {content:first, title:document.title, length:500, textContent:first}; };
            """)
        #expect(truncated["html"] == "")
    }

    @Test func decksRecommendationsAndReformattedPoetryDoNotRejectAnArticle() async throws {
        let raw = try resource("article-with-deck-and-poetry")
        let url = "https://www.thenation.com/article/culture/line-breaks/"
        let result = try await capture(raw, url: url)
        #expect(result["contentFormat"] == "article")
        let html = try #require(result["html"])
        for phrase in ["Opening body paragraph", "Middle body paragraph", "Closing body paragraph",
                       "First verse begins", "Its final line reaches the sea", "Second verse begins", "The last line brings us home"] {
            #expect(html.contains(phrase))
        }
        // Model an extractor that omits the deck/cards and changes poem layout.
        let setup = """
            Readability.prototype.parse = function () {
                var article = document.querySelector('article').cloneNode(true);
                article.querySelectorAll('.article-title__dek, .collections').forEach(n => n.remove());
                article.querySelectorAll('br').forEach(n => n.replaceWith(' '));
                return {content:article.innerHTML, title:document.title, length:article.textContent.length, textContent:article.textContent};
            };
            """
        let reformatted = try await capture(raw, url: url, setup: setup)
        #expect(reformatted["contentFormat"] == "article")
        let truncated = try await capture(raw, url: url, setup: setup + """
            var parse = Readability.prototype.parse;
            Readability.prototype.parse = function () {
                var result = parse();
                var node = document.createElement('div'); node.innerHTML = result.content;
                node.querySelectorAll('blockquote').forEach(n => n.remove());
                result.content = node.innerHTML; return result;
            };
            """)
        #expect(truncated["html"] == "")
    }

    @Test func responsiveAndLazyImagesUseResolvedSources() async throws {
        let raw = try resource("inline-charts").replacingOccurrences(of: "</article>", with: """
            <img id="selected" src="/placeholder.jpg" srcset="/small.jpg 1x, /large.jpg 2x">
            <img src="data:image/gif;base64,AAAA" data-src="/lazy.jpg">
            <img srcset="/medium.jpg?crop=1,2 640w, /largest.jpg 1280w">
            <picture><source media="(min-width:9999px)" srcset="/wrong.jpg 2x"><source srcset="/picture.jpg 2x"><img alt="Picture"></picture>
            </article>
            """)
        let result = try await capture(raw, url: "https://example.com/charts", setup: """
            document.querySelectorAll('img').forEach(img => Object.defineProperty(img, 'currentSrc', {value:''}));
            Object.defineProperty(document.querySelector('#selected'), 'currentSrc', {value:'https://example.com/browser-selected.jpg'});
            """.replacingOccurrences(of: "{value:''}", with: "{value:'', configurable:true}"))
        let html = try #require(result["html"])
        for path in ["browser-selected.jpg", "lazy.jpg", "largest.jpg", "picture.jpg"] {
            #expect(html.contains("https://example.com/\(path)"))
        }
        #expect(!html.contains("wrong.jpg"))
        #expect(!html.contains("srcset="))
        #expect(!html.contains("placeholder.jpg"))
    }

    @Test func shortIdentifiedIllustratedArticlesWorkBeyondPublisherAdapters() async throws {
        let raw = """
            <html><head><title>Birds on a pier</title><link rel="canonical" href="https://example.com/birds"><meta property="og:type" content="article">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'"></head><body><article><h1>Birds on a pier</h1>
            <figure><img src="https://example.com/birds.jpg" alt="Birds"></figure>
            <p>The pier has become a gathering place for birds while it is closed for repairs.</p></article></body></html>
            """
        let result = try await capture(raw, url: "https://example.com/birds")
        #expect(result["contentFormat"] == "article")
        #expect(result["html"]?.contains("birds.jpg") == true)
        let uncertain = try await capture(raw.replacingOccurrences(of: "<meta property=\"og:type\" content=\"article\">", with: ""), url: "https://example.com/birds")
        #expect(uncertain["html"] == "")
    }

    @Test func socialTitlesMatchTheBackendPolicy() async throws {
        let view = WKWebView()
        let loader = ReliabilityPageLoader()
        await loader.load("<html><body></body></html>", into: view, url: URL(string: "https://example.com")!)
        let cases = try resource("social-titles", extension: "json")
        let result = try await view.callAsyncJavaScript(script() + """
            return JSON.parse(cases).map(c => ({ actual: MagpieCapture.socialTitle(c.url, c.title, c.text, c.headline), expected: c.expected }));
            """, arguments: ["cases": cases], in: nil, contentWorld: .page)
        for row in try #require(result as? [[String: String]]) {
            #expect(row["actual"] == row["expected"])
        }
    }

    @Test func socialCapturePreviewTitleDoesNotRepeatTheBody() async throws {
        let text = "A small discovery. " + String(repeating: "Detailed observations about the whole story. ", count: 40)
        let raw = "<html><head><title>Writer on X: &quot;\(text)&quot; / X</title></head><body><article><p>\(text)</p></article></body></html>"
        let result = try await capture(raw, url: "https://x.com/writer/status/123")
        #expect(result["title"] == "@writer: A small discovery.")
        #expect(result["html"]?.components(separatedBy: "Detailed observations").count == 41)
        #expect(result["preview"]?.hasPrefix("A small discovery.") == true)
    }

    @Test func sanitizedChartImagesRenderAtNarrowReaderWidths() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let loader = ReliabilityPageLoader()
        await loader.load(try resource("static-chart"), into: view, url: URL(string: "https://example.com")!)
        let result = try await view.callAsyncJavaScript("""
            const image = document.querySelector('img');
            await image.decode();
            const canvas = document.createElement('canvas');
            canvas.width = 640; canvas.height = 420;
            const context = canvas.getContext('2d');
            context.drawImage(image, 0, 0, 640, 420);
            const circle = context.getImageData(150, 150, 1, 1).data;
            const background = context.getImageData(600, 200, 1, 1).data;
            return [image.naturalWidth, image.naturalHeight, Math.round(image.getBoundingClientRect().width),
                document.documentElement.scrollWidth, ...circle, ...background];
            """, arguments: [:], in: nil, contentWorld: .page)
        let metrics = try #require(result as? [Int])
        #expect(metrics[0] > 0)
        #expect(metrics[1] > 0)
        #expect(abs(Double(metrics[0]) / Double(metrics[1]) - 640.0 / 420.0) < 0.02)
        #expect(metrics[2] <= 320)
        #expect(metrics[3] <= 320)
        #expect(Array(metrics[4..<8]) == [255, 85, 0, 255])
        #expect(Array(metrics[8..<12]) == [255, 255, 255, 255])
    }
}
