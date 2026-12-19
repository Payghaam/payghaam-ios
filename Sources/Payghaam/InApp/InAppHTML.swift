import Foundation

/// Turns a message's HTML into the document the webview loads.
///
/// The message itself carries no script: buttons say what they do through
/// `data-pg-*` attributes (see compile.ts in the server repo's dashboard), and
/// the one script on the page is ours. A Content-Security-Policy whose
/// script-src is a fresh nonce enforces that: inline scripts, `on*` handlers
/// and remote scripts in the message HTML are blocked by the webview itself,
/// so a message that slipped past the server's checks still cannot run code
/// next to the native bridge. The Android SDK prepares documents the same way.
enum InAppHTML {
    static let rtlLanguages: Set<String> = ["ar", "fa", "he", "ur", "ps", "sd", "ug", "yi", "dv", "ckb"]

    static func isRTL(_ language: String?) -> Bool {
        guard let language else { return false }
        let base = language.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        return rtlLanguages.contains(base)
    }

    static func newNonce() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    static func csp(nonce: String) -> String {
        [
            "default-src 'none'",
            "img-src https: http: data:",
            "media-src https: http: data:",
            "style-src 'unsafe-inline' https:",
            "font-src https: data:",
            "script-src 'nonce-\(nonce)'",
        ].joined(separator: "; ")
    }

    /// Posts taps to native as `{ action: "click", buttonId, actions: [...] }`,
    /// the button's action list (`data-pg-actions`, or the older single
    /// `data-pg-action` turned into a list of one). Listens in the capture
    /// phase so the message's markup cannot swallow a tap before we see it. A
    /// tap on the overlay itself (the backdrop, not the panel) closes the
    /// message when the author allowed it, and `data-pg-auto-dismiss` on the
    /// overlay closes it after that many seconds. The timer runs here so it is
    /// the same on every platform.
    static func bridgeScript(nonce: String) -> String {
        """
        <script nonce="\(nonce)">
        (function () {
          function send(m) {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.payghaam) {
              window.webkit.messageHandlers.payghaam.postMessage(m);
            } else if (window.PayghaamInApp) {
              window.PayghaamInApp.postMessage(JSON.stringify(m));
            }
          }
          // Mobile WebKit and Chromium move a tap that hits nothing clickable onto
          // a nearby button ("touch adjustment"). On iOS a tap a few pixels into
          // the gap above a transparent "Not now" fired the "Shop now" above it
          // and opened the browser. So the action comes from the element under
          // the finger; a tap on no button does nothing.
          function stepsOf(el) {
            var list = el.getAttribute('data-pg-actions');
            if (list !== null) {
              try { var parsed = JSON.parse(list); return Array.isArray(parsed) ? parsed : []; } catch (_) { return []; }
            }
            var a = el.getAttribute('data-pg-action');
            if (a === 'open_url') return [{ type: 'open_url', url: el.getAttribute('data-pg-url') }];
            if (a === 'add_tag') return [{ type: 'add_tag', key: el.getAttribute('data-pg-tag-key'), value: el.getAttribute('data-pg-tag-value') }];
            if (a === 'request_push') return [{ type: 'request_push' }];
            return [];
          }
          var BUTTONS = '[data-pg-actions], [data-pg-action]';
          var touched = null;
          document.addEventListener('touchend', function (e) {
            var p = e.changedTouches && e.changedTouches[0];
            touched = p ? { el: document.elementFromPoint(p.clientX, p.clientY), at: Date.now() } : null;
          }, true);
          document.addEventListener('click', function (e) {
            var t = e.target;
            if (touched && Date.now() - touched.at < 1000) t = touched.el;
            touched = null;
            var el = t && t.closest ? t.closest(BUTTONS) : null;
            var hit = t && t.closest ? t.closest(BUTTONS + ', a[href]') : null;
            var clicked = e.target && e.target.closest ? e.target.closest(BUTTONS + ', a[href]') : null;
            if (clicked && clicked !== hit) {
              // Stop the adjusted target too, including a plain link.
              e.preventDefault();
              e.stopPropagation();
            }
            if (el) {
              e.preventDefault();
              e.stopPropagation();
              send({ action: 'click', buttonId: el.getAttribute('data-pg-button-id'), actions: stepsOf(el) });
              return;
            }
            if (t && t.classList && t.classList.contains('pg-overlay') && t.getAttribute('data-pg-dismiss') === 'true') {
              e.preventDefault();
              send({ action: 'backdrop' });
            }
          }, true);
          var overlay = document.querySelector('.pg-overlay');
          var after = overlay ? parseFloat(overlay.getAttribute('data-pg-auto-dismiss')) : NaN;
          if (after > 0) setTimeout(function () { send({ action: 'timeout' }); }, after * 1000);
          send({ action: 'ready' });
        })();
        </script>
        """
    }

    static func prepare(_ html: String, language: String?, nonce: String) -> String {
        let head = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp(nonce: nonce))\">"
        let tail = bridgeScript(nonce: nonce)
        // The bridge goes at the end of <body> so `closest` and the overlay exist
        // when it runs; the CSP goes first in <head> so it applies to everything.
        if let headRange = html.range(of: "<head>", options: .caseInsensitive) {
            var doc = html
            doc.insert(contentsOf: head, at: headRange.upperBound)
            if let bodyEnd = doc.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
                doc.insert(contentsOf: tail, at: bodyEnd.lowerBound)
            } else {
                doc += tail
            }
            return doc
        }
        // A fragment rather than a document: wrap it, with the viewport the
        // studio's documents carry so safe-area insets work.
        let dir = isRTL(language) ? " dir=\"rtl\"" : ""
        return """
        <!DOCTYPE html><html\(dir)><head><meta charset="utf-8">\(head)\
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">\
        </head><body style="margin:0;background:transparent">\(html)\(tail)</body></html>
        """
    }
}

/// One thing a button does. A button's list runs in order after the message
/// closes.
enum InAppStep: Equatable {
    case openUrl(URL)
    case addTag(key: String, value: String)
    case removeTag(key: String)
    case trackEvent(name: String)
    case requestPush

    /// nil for anything this version does not know or cannot run safely, so a
    /// message cannot reach native code through an action we never defined.
    /// The rest of the list still runs.
    init?(_ raw: [String: Any]) {
        func str(_ k: String) -> String? {
            guard let v = raw[k] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return v
        }
        switch raw["type"] as? String {
        case "open_url":
            guard let url = InAppStep.safeURL(str("url")) else { return nil }
            self = .openUrl(url)
        case "add_tag":
            guard let key = str("key") else { return nil }
            self = .addTag(key: key, value: raw["value"] as? String ?? "")
        case "remove_tag":
            guard let key = str("key") else { return nil }
            self = .removeTag(key: key)
        case "track_event":
            guard let name = str("name") else { return nil }
            self = .trackEvent(name: name)
        case "request_push":
            self = .requestPush
        default:
            return nil
        }
    }

    static func safeURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), !["javascript", "data", "file", "about"].contains(scheme)
        else { return nil }
        return url
    }

    var name: String {
        switch self {
        case .openUrl: return "open_url"
        case .addTag: return "add_tag"
        case .removeTag: return "remove_tag"
        case .trackEvent: return "track_event"
        case .requestPush: return "request_push"
        }
    }
}

/// A message from the bridge script.
enum InAppAction: Equatable {
    case ready
    /// A button: its id and what it does. An empty list only closes.
    case click(buttonId: String?, steps: [InAppStep])
    case backdrop
    /// The author's auto-dismiss time ran out.
    case timeout

    init?(_ body: [String: Any]) {
        switch body["action"] as? String {
        case "ready": self = .ready
        case "backdrop": self = .backdrop
        case "timeout": self = .timeout
        case "click":
            let id = (body["buttonId"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            let raw = body["actions"] as? [[String: Any]] ?? []
            self = .click(buttonId: id, steps: raw.compactMap(InAppStep.init))
        default: return nil
        }
    }
}
