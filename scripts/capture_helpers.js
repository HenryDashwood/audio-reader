// Capture policy shared in behavior with backend page_capture.py/images.py.
// This runs on a clone; publisher scripts are never copied into saved articles.
var MagpieCapture = {
    normalizeLinkLabels: function (page) {
        // Accessibility-only link annotations are not article prose. Retain
        // screen-reader text when it supplies the link's only label.
        page.querySelectorAll('a').forEach(function (link) {
            var labels = Array.from(link.querySelectorAll('.visually-hidden, .sr-only, .screen-reader-text'));
            var visible = link.cloneNode(true);
            visible.querySelectorAll('.visually-hidden, .sr-only, .screen-reader-text').forEach(function (node) { node.remove(); });
            if (visible.textContent.trim()) labels.forEach(function (node) { node.remove(); });
        });
    },
    flattenedArticle: function (page, nodes, source) {
        // Retry only inside a single, title-identified semantic article. Layout
        // divs can make a scorer choose one section instead of the whole story.
        if (nodes.length !== 1) return null;
        var root = nodes[0], headings = root.querySelectorAll('h1');
        if (headings.length !== 1) return null;
        var words = headings[0].textContent.toLowerCase().match(/[\p{L}\p{N}]+/gu) || [];
        var hints = [source.title, (source.querySelector('meta[property="og:title"]') || {}).content || ''];
        if (words.length < 3 || !hints.some(function (hint) {
            var other = new Set(hint.toLowerCase().match(/[\p{L}\p{N}]+/gu) || []);
            return words.filter(function (word) { return other.has(word); }).length / words.length >= 0.75;
        })) return null;
        var retry = page.cloneNode(false);
        retry.appendChild(page.documentElement.cloneNode(false));
        retry.documentElement.appendChild(source.head.cloneNode(true));
        retry.head.querySelectorAll('script, style').forEach(function (node) { node.remove(); });
        var body = retry.createElement('body'), article = root.cloneNode(true);
        article.querySelectorAll('aside, nav, form, footer, article, [role="complementary"]').forEach(function (node) { node.remove(); });
        article.querySelectorAll('h2, h3, h4').forEach(function (heading) {
            // A headed list of links is navigation. A section with its own
            // unlinked prose remains part of the story, even under this label.
            if (!/^(?:related (?:topics|(?:internet )?links|posts|articles|stories)|(?:more|recommended|popular|recent) (?:posts|articles|stories))(?:\s|$)/i.test(heading.textContent.trim())) return;
            var box = heading.parentElement;
            while (box && box !== article && !box.querySelector('a[href], p')) box = box.parentElement;
            if (!box || box === article || box.querySelector('h1, h2, h3, h4') !== heading) return;
            var prose = Array.from(box.querySelectorAll('p')).some(function (p) {
                if (p.closest('a[href]')) return false;
                var text = p.textContent.trim(), linked = Array.from(p.querySelectorAll('a')).reduce(function (n, a) { return n + a.textContent.length; }, 0);
                return text && linked < text.length / 2;
            });
            if (!prose) box.remove();
        });
        article.querySelectorAll('[class], [id]').forEach(function (node) {
            if (/(?:^|\s)(?:sidebar(?:[-_]\S+)?|td-(?:ss-)?main-sidebar)(?:\s|$)/i.test(
                (node.getAttribute('class') || '') + ' ' + node.id)) node.remove();
        });
        article.querySelectorAll('div').forEach(function (node) {
            if (node.hasAttribute('lang') || node.hasAttribute('dir')) return;
            while (node.firstChild) node.parentNode.insertBefore(node.firstChild, node);
            node.remove();
        });
        body.appendChild(article);
        retry.documentElement.appendChild(body);
        return retry;
    },
    removeRecommendations: function (page, source) {
        var normalize = function (text) { return text.replace(/\s+/g, ' ').trim().toLowerCase(); };
        var hints = [source.title, (source.querySelector('meta[property="og:title"]') || {}).content || ''].map(normalize);
        var headings = Array.from(page.querySelectorAll('h1')).filter(function (heading) {
            var text = normalize(heading.textContent);
            return text.length >= 8 && !heading.closest('a, blockquote, pre, code')
                && hints.some(function (hint) { return hint.includes(text); });
        });
        if (headings.length !== 1) return;
        var primary = headings[0], scope = null;
        page.querySelectorAll('h2, h3, h4').forEach(function (heading) {
            if (!heading.isConnected || heading.closest('blockquote, pre, code')
                || !/^(?:related|recommended|popular|recent|more) (?:posts|articles|stories)$/.test(normalize(heading.textContent))) return;
            // Remove only a separately headed branch beside the identified story.
            // Never cut the document at a phrase: it can be a real subsection,
            // and the article may continue in later sibling containers.
            var common = primary.parentElement;
            while (common && !common.contains(heading)) common = common.parentElement;
            if (!common) return;
            var branch = heading;
            while (branch.parentElement !== common) branch = branch.parentElement;
            if (branch === heading || branch.contains(primary)
                || branch.querySelector('h1, h2, h3, h4') !== heading) return;
            var semantic = branch.closest('article');
            if (semantic && semantic.contains(primary)) return;
            var proseBefore = Array.from(branch.querySelectorAll('p, blockquote, pre, figure, ul, ol, table')).some(function (node) {
                return Boolean(node.compareDocumentPosition(heading) & 4) && node.textContent.trim().length > 0;
            });
            if (!proseBefore) {
                // Keep the narrowest common container: it retains sibling parts
                // of the story while excluding other feeds elsewhere on the page.
                if (!scope || scope.contains(common)) scope = common;
                branch.remove();
            }
        });
        return scope;
    },
    webImage: function (value, base) {
        if (!value || !value.trim()) return null;
        try {
            var url = new URL(value.trim(), base);
            return /^https?:$/.test(url.protocol) && !url.username && !url.password ? url.href : null;
        } catch (_) { return null; }
    },
    srcsetImage: function (value, base) {
        var best = null, score = -1;
        var pattern = /(?:^|,\s*)(\S+)\s+(\d+(?:\.\d+)?)([wx])(?=\s*(?:,|$))/g;
        var match;
        while ((match = pattern.exec(value))) {
            var url = this.webImage(match[1], base);
            if (url && Number(match[2]) > score) { best = url; score = Number(match[2]); }
        }
        return best || (!/[\s,]/.test(value) ? this.webImage(value, base) : null);
    },
    normalizeImage: function (live, clone, base) {
        var self = this;
        var lazy = ['data-src', 'data-original', 'data-lazy-src'].map(function (key) {
            return self.webImage(live.getAttribute(key), base);
        }).find(Boolean);
        var source = this.webImage(live.currentSrc, base);
        // A loaded responsive source is authoritative, unless it is still a
        // one-pixel placeholder with an explicit lazy replacement.
        if (lazy && source === this.webImage(live.getAttribute('src'), base)
            && (!live.complete || live.naturalWidth <= 1)) source = null;
        source = source || lazy || this.srcsetImage(live.getAttribute('data-srcset') || '', base)
            || this.srcsetImage(live.getAttribute('srcset') || '', base);
        if (!source && live.parentElement.tagName === 'PICTURE') {
            Array.from(live.parentElement.querySelectorAll('source')).some(function (candidate) {
                if (candidate.media && !window.matchMedia(candidate.media).matches) return false;
                if (candidate.type && !/^image\/(avif|webp|png|jpeg|gif|svg\+xml)$/.test(candidate.type)) return false;
                source = self.srcsetImage(candidate.getAttribute('srcset') || candidate.getAttribute('data-srcset') || '', base);
                return Boolean(source);
            });
        }
        source = source || this.webImage(live.getAttribute('src'), base);
        if (!source) {
            var embedded = (live.getAttribute('src') || '').trim();
            if (this.inlineRaster(embedded) || /^data:image\/svg\+xml;base64,/.test(embedded)) source = embedded;
            else if (/^data:/i.test(embedded)) clone.removeAttribute('src');
        }
        if (source) clone.setAttribute('src', source);
        ['srcset', 'sizes', 'data-srcset', 'data-src', 'data-original', 'data-lazy-src', 'loading'].forEach(function (key) {
            clone.removeAttribute(key);
        });
    },
    inlineRaster: function (value) {
        return /^data:image\/(png|jpeg);base64,[A-Za-z0-9+/=\s]+$/i.test(value);
    },
    publisherBody: function (page, address, source) {
        var layout = MagpieCapturePolicy.layout(address), body = page.createElement('article');
        if (source && MagpieCapturePolicy.mediaWikiBody(source)) {
            var wiki = page.querySelector('#mw-content-text.mw-parser-output, #mw-content-text .mw-parser-output');
            if (!wiki || !wiki.isConnected || !Array.from(wiki.querySelectorAll('p')).some(function (p) {
                return p.textContent.trim().length >= 40;
            })) throw new Error('no-article');
            var heading = page.createElement('h1');
            heading.textContent = source.querySelector('h1').textContent.trim();
            body.appendChild(heading);
            body.appendChild(wiki.cloneNode(true));
            body.querySelectorAll('button, .mw-editsection, .toc, .navbox, .vertical-navbox').forEach(function (node) { node.remove(); });
        } else if (layout === 'split-prose') {
            var mains = page.querySelectorAll('main'), headings = page.querySelectorAll('main h1');
            if (mains.length !== 1 || headings.length !== 1) throw new Error('Uncertain publisher layout');
            var excluded = function (node) { return Boolean(node.closest('aside, nav, form, footer, article, .prose-sans')); };
            var prose = Array.from(mains[0].querySelectorAll('div.prose')).filter(function (node) {
                return !excluded(node) && node.querySelector('p, h2, h3, ul, ol, blockquote, pre, table');
            });
            var columns = new Set(prose.map(function (node) { return node.parentElement; }));
            if (!columns.size) throw new Error('Missing publisher body');
            body.appendChild(headings[0].cloneNode(true));
            var selected = new Set();
            mains[0].querySelectorAll('.prose, figure, img').forEach(function (node) {
                if (!['FIGURE', 'IMG'].includes(node.tagName) && !prose.includes(node)) return;
                var ancestors = [], parent = node.parentElement;
                while (parent) { ancestors.push(parent); parent = parent.parentElement; }
                if (!ancestors.some(function (a) { return columns.has(a); }) || excluded(node)
                    || ancestors.some(function (a) { return selected.has(a); })) return;
                if (node.tagName === 'FIGURE' && !node.querySelector('img, svg')) return;
                selected.add(node);
                var captured = node.cloneNode(true);
                if (node.tagName === 'IMG') {
                    var caption = node.parentElement.nextElementSibling;
                    if (caption && caption.tagName === 'DIV' && !caption.querySelector('p, img, svg, script, form')
                        && caption.textContent.trim().length > 0 && caption.textContent.trim().length <= 500) {
                        var figure = page.createElement('figure'), label = page.createElement('figcaption');
                        label.textContent = caption.textContent.trim();
                        figure.appendChild(captured); figure.appendChild(label); captured = figure;
                    }
                }
                body.appendChild(captured);
            });
            if (Array.from(body.querySelectorAll('p')).reduce(function (count, p) { return count + p.textContent.trim().length; }, 0) < 350) {
                throw new Error('Incomplete publisher body');
            }
        } else if (layout === 'illustrated-note') {
            var entries = page.querySelectorAll('div.entry.entryPage');
            if (entries.length !== 1) throw new Error('Uncertain sighting');
            var contents = entries[0].querySelectorAll('div.beat-content');
            if (contents.length !== 1) throw new Error('Missing sighting body');
            Array.from(contents[0].children).forEach(function (node) {
                if (node.localName === 'captioned-image-gallery' || node.classList.contains('beat-note')) body.appendChild(node.cloneNode(true));
            });
            if (!body.querySelector('img') || !Array.from(body.querySelectorAll('p')).some(function (p) { return p.textContent.trim(); })) {
                throw new Error('Incomplete sighting');
            }
        } else if (layout === 'markdown-post') {
            var posts = page.querySelectorAll('div#doc.markdown-body');
            if (posts.length !== 1) throw new Error('no-article');
            var postHeadings = posts[0].querySelectorAll(':scope > h1');
            var normalise = function (text) { return text.replace(/\s+/g, ' ').trim(); };
            if (postHeadings.length !== 1 || !normalise(source.title) || normalise(postHeadings[0].textContent) !== normalise(source.title)) {
                throw new Error('no-article');
            }
            // The generated post is a single stream of sibling blocks. Copy
            // it in document order, skipping the header's date and index link.
            for (var node = postHeadings[0]; node; node = node.nextSibling) body.appendChild(node.cloneNode(true));
            var header = body.firstElementChild.nextElementSibling;
            while (header && ['SMALL', 'BR', 'META', 'TITLE'].includes(header.tagName)) {
                var next = header.nextElementSibling;
                header.remove();
                header = next;
            }
            if (!Array.from(body.querySelectorAll('p')).some(function (p) { return p.textContent.trim(); })) throw new Error('no-article');
        } else { return null; }
        body.querySelectorAll('script, style, form, nav, aside, footer, article, .prose-sans').forEach(function (node) { node.remove(); });
        if (layout === 'split-prose'
            && Array.from(body.querySelectorAll('p')).reduce(function (count, p) { return count + p.textContent.trim().length; }, 0) < 350) {
            throw new Error('Incomplete publisher body');
        }
        return body;
    },
    socialAuthor: function (address) { return MagpieCapturePolicy.socialAuthor(address); },
    socialTitle: function (address, title, text, headline) {
        var author = this.socialAuthor(address);
        if (!author) return title;
        if (headline && !['post', 'thread', 'home', 'x', 'twitter'].includes(headline.trim().toLowerCase())) return headline.trim().slice(0, 500);
        var prefix = '@' + author + ': ';
        if (title.startsWith(prefix) && Array.from(title).length <= 100) return title;
        var quoted = title.match(/ on (?:X|Twitter):\s*["“]([\s\S]*)/);
        var opening = (quoted ? quoted[1] : text).replace(/https?:\/\/\S+/g, '').trim().split(/\n|(?<=[.!?])\s/)[0];
        opening = opening.replace(/\s+/g, ' ').replace(/^[ "“”]+|[ "“”]+$/g, '')
            .replace(/["”]\s*\/\s*(?:X|Twitter)$/, '').replace(/^[ "“”]+|[ "“”]+$/g, '');
        if (!opening) return 'Post by @' + author;
        var limit = 100 - prefix.length, characters = Array.from(opening);
        if (characters.length > limit) {
            var end = characters.slice(0, limit - 1).join('');
            if (!/\s/.test(characters[limit - 1]) && end.includes(' ')) end = end.slice(0, end.lastIndexOf(' '));
            opening = end.trimEnd() + '…';
        }
        return prefix + opening;
    },
    proseText: function (node) {
        var copy = node.cloneNode(true);
        copy.querySelectorAll('script, style, svg, iframe').forEach(function (media) { media.remove(); });
        return copy.textContent.replace(/\s+/g, ' ').trim();
    },
    paragraphs: function (nodes) {
        var self = this;
        var result = [];
        nodes.forEach(function (root) {
            root.querySelectorAll('p').forEach(function (p) {
                var parent = p;
                while (parent) {
                    if (['ASIDE', 'NAV', 'FORM', 'FOOTER'].includes(parent.tagName)
                        // Publisher decks and recommendation cards are summaries, not body prose.
                        || parent.classList.contains('article-title__dek') || parent.classList.contains('collections__card')
                        || /related|newsletter|comment|social|share|promo|author|footer/i.test((parent.getAttribute('class') || '') + ' ' + parent.id)
                        || /(?:^|\s)(?:sidebar(?:[-_]\S+)?|td-(?:ss-)?main-sidebar)(?:\s|$)/i.test((parent.getAttribute('class') || '') + ' ' + parent.id)) return;
                    parent = parent.parentElement;
                }
                // Widgets injected by JavaScript can put block elements inside a
                // paragraph, even though an HTML parser would split that markup.
                // Compare the paragraph's own inline prose; nested paragraphs are
                // checked separately. Removed widget controls are not lost prose.
                var inline = p.cloneNode(true);
                inline.querySelectorAll('div, section, article, p, aside, nav, footer, form, button').forEach(function (node) { node.remove(); });
                var text = self.proseText(inline);
                var linked = Array.from(p.querySelectorAll('a')).reduce(function (count, a) { return count + a.textContent.length; }, 0);
                if (text.length >= 80 && linked < text.length / 2) result.push(text);
            });
        });
        return result;
    },
    missingProse: function (paragraphs, body) {
        // Extraction rewrites line breaks and paragraph boundaries. Compare the
        // actual characters so harmless whitespace changes do not reject poetry.
        var text = this.proseText(body).replace(/\s/g, '');
        var missing = paragraphs.filter(function (p) { return !text.includes(p.replace(/\s/g, '')); });
        return missing.length >= 2 || missing.some(function (p) { return p.length >= 160; });
    }
};
