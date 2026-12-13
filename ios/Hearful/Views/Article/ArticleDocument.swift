import Foundation

enum ArticleDocument {
    private static let styleNonce = UUID().uuidString

    /// Everything above the first paragraph: the article's title, then the
    /// podcast or publication it belongs to, its author, and when it was
    /// published.
    ///
    /// Title and byline live in the document rather than in the bar above it,
    /// so they scroll away like the top of any article instead of sitting
    /// over it for the whole read — and so the title is said once rather than
    /// twice, an inch apart, which is what the navigation bar made of it.
    ///
    /// The byline used to end with how long the article would take to hear.
    /// That is a fact about the app rather than about the piece, and the
    /// scrubber says it the moment she starts listening anyway.
    static func header(
        title: String, feedTitle: String?, feedURL: URL?, author: String?, publishedAt: Date?
    ) -> String {
        var header = "<h1>\(escaped(title))</h1>"
        var meta: [String] = []
        let publication = feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let feedTitle = publication, !feedTitle.isEmpty {
            let name = escaped(feedTitle)
            meta.append(feedURL == nil ? name : "<a href=\"hearful://feed\">\(name)</a>")
        }

        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines),
            !author.isEmpty
        {
            // Feeds sometimes fall back to their own publication-level author.
            // Repeating the same name on either side of a dot adds no useful
            // information; item-specific authors still appear here.
            let duplicatesPublication =
                publication.map {
                    $0.caseInsensitiveCompare(author) == .orderedSame
                } ?? false
            if !duplicatesPublication {
                meta.append(escaped(author))
            }
        }
        // Cached items from an older backend may not name their feed; the line
        // then contains whichever author or date is available, or is not there.
        if let publishedAt {
            meta.append(
                escaped(
                    publishedAt.formatted(.dateTime.day().month(.wide).year())))
        }
        if !meta.isEmpty {
            header += "<p class=\"meta\">\(meta.joined(separator: " · "))</p>"
        }
        return header
    }

    nonisolated static func paragraphs(_ text: String) -> String {
        text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { "<p>\(escaped($0))</p>" }
            .joined()
    }

    /// Separates prose that is actually spoken from the title and byline above
    /// it. The marker bridge never has to guess whether those extra visible
    /// words belong to the speech timeline.
    static func articleBody(_ body: String) -> String {
        "<main id=\"hearful-article-body\">\(body)</main>"
    }

    /// Wraps an article's body in a stylesheet built for reading.
    ///
    /// The body size is passed in rather than left to the web view's default,
    /// which is a fixed sixteen pixels and ignores the text size set on the
    /// phone — the one setting a person who is losing their sight has almost
    /// certainly already turned up.
    static func page(body: String, pointSize: CGFloat, baseURL: URL? = nil) -> String {
        let nonce = styleNonce
        let base = baseURL.flatMap { url -> String? in
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            let escaped = escaped(url.absoluteString)
                .replacingOccurrences(of: "\"", with: "&quot;")
            return "<base href=\"\(escaped)\">"
        } ?? ""
        return """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: http: data:; frame-src https://www.youtube-nocookie.com/embed/ https://player.vimeo.com/video/; style-src 'nonce-\(nonce)'; base-uri https: http:; form-action 'none'">
        \(base)
        <style nonce="\(nonce)">
          :root { color-scheme: light dark; --ink: #000; --quiet: #6c6c70; --rule: #d1d1d6; }
          @media (prefers-color-scheme: dark) {
            :root { --ink: #fff; --quiet: #98989f; --rule: #38383a; }
          }
          body {
            margin: 0 16px 48px;
            padding-top: 4px;
            background: transparent;
            color: var(--ink);
            font: \(pointSize)px/1.55 -apple-system, system-ui, sans-serif;
            -webkit-text-size-adjust: none;
            overflow-wrap: break-word;
          }
          h1 { font-size: 1.5em; line-height: 1.25; margin: 0.4em 0 0.2em; }
          h2, h3, h4 { line-height: 1.3; margin: 1.4em 0 0.4em; }
          h2 { font-size: 1.25em; }
          h3, h4 { font-size: 1.1em; }
          p, ul, ol, blockquote, pre, table { margin: 0 0 1em; }
          p.meta { color: var(--quiet); font-size: 0.9em; margin-bottom: 1.4em; }
          /* Pictures are the reason this is a web view; letting one push the
             page sideways would undo that. */
          img { max-width: 100%; height: auto; display: block; margin: 1em auto; }
          iframe { display: block; width: 100%; aspect-ratio: 16 / 9; min-height: 200px; border: 0; margin: 1em 0; }
          figure { margin: 1em 0; }
          figcaption { color: var(--quiet); font-size: 0.88em; text-align: center; }
          blockquote {
            margin-left: 0; padding-left: 1em;
            border-left: 3px solid var(--rule); color: var(--quiet);
          }
          /* Whatever an article turns out to contain, the page itself never
             scrolls sideways. Code, tables and formulas scroll inside their
             own boxes below; anything else too wide for the phone is cut off
             at the edge, which loses the end of one line rather than letting
             every paragraph slide about under the thumb. A box of its own
             rather than a rule on the body, because iOS WebKit pans the page
             regardless of what the body says about its overflow. */
          #hearful-page { overflow-x: clip; }
          /* Code, tables and formulas scroll inside themselves rather than
             making the whole article scroll sideways. */
          pre { overflow-x: auto; font-size: 0.9em; }
          /* Maths arrives as MathML, which WebKit sets itself in the article's
             own font. An equation on its own line comes in a box of its own,
             because WebKit will not scroll a <math> element however it is
             styled — it widens the article instead, and then every paragraph
             of it slides about under the thumb. */
          .formula {
            display: block;
            overflow-x: auto;
            overflow-y: hidden;
            margin: 1.2em 0;
          }
          /* Centred where it fits, and hard against the left edge where it
             does not, so a long equation is read from its beginning. */
          .formula > math { width: max-content; margin: 0 auto; }
          table { display: block; overflow-x: auto; border-collapse: collapse; }
          th, td { border: 1px solid var(--rule); padding: 0.4em 0.6em; text-align: left; }
          hr { border: 0; border-top: 1px solid var(--rule); margin: 2em 0; }
          a { color: -apple-system-blue; }
        </style>
        </head>
        <body><div id="hearful-page">\(body)</div></body>
        </html>
        """
    }

    /// Text on its way into a document, so an article about `<script>` reads
    /// as one rather than becoming one.
    nonisolated static func escaped(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
