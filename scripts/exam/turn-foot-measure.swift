import AppKit
import WebKit
let root = CommandLine.arguments[1]   // worktree root
let outPNG = CommandLine.arguments[2]
let ts = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : ""
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
let cfg = WKWebViewConfiguration()
cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), configuration: cfg)
win.contentView = wv
win.orderBack(nil)
final class D: NSObject, WKNavigationDelegate {
  var done = false
  func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
    let js = """
    return await (async () => {
      const sleep = ms => new Promise(r => setTimeout(r, ms));
      await sleep(600);
      const wb = window.wb || window.__wb;
      const text = '量測樣本回覆';
      wb.localUser({ uuid: 'u1', text: '量測樣本問題' });
      wb.setBusy(true);
      const ev = e => wb.event({ type: 'stream_event', event: e, parent_tool_use_id: null, api_message_id: 'a1' });
      ev({ type: 'message_start', message: { id: 'a1' } });
      ev({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
      ev({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } });
      ev({ type: 'content_block_stop', index: 0 });
      wb.event({ type: 'assistant', message: { id: 'a1', role: 'assistant', content: [{ type: 'text', text }] } });
      const res = { type: 'result', subtype: 'success', is_error: false, duration_ms: 11000 };
      const TS = '\(ts)';
      if (TS) res.timestamp = TS;
      wb.event(res);
      wb.setBusy(false);
      await sleep(600);
      const metas = [...document.querySelectorAll('.turn-foot-meta')].filter(x => x.textContent.includes('11'));
      const t = metas[metas.length-1].closest('.turn');
      const r = e => { const b = e.getBoundingClientRect(); return { l: b.left, r: b.right, t: b.top, b: b.bottom, w: b.width, h: b.height }; };
      const copy = t.querySelector('.turn-copy'), quote = t.querySelector('.turn-foot .quote-toggle') || t.querySelector('.quote-toggle'), meta = t.querySelector('.turn-foot-meta');
      const csvg = copy.querySelector('svg'), qsvg = quote.querySelector('svg');
      return JSON.stringify({ meta: meta ? meta.textContent : null, copyIcon: r(csvg), quoteIcon: r(qsvg), metaRect: meta ? r(meta) : null, copyBtn: r(copy), quoteBtn: r(quote) });
    })()
    """
    w.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { res in
      switch res {
      case .success(let v): print("RESULT", v)
      case .failure(let e): print("ERR", e)
      }
      let cfg = WKSnapshotConfiguration()
      w.takeSnapshot(with: cfg) { img, _ in
        if let img = img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
          try? png.write(to: URL(fileURLWithPath: outPNG)); print("PNG", outPNG)
        }
        self.done = true
      }
    }
  }
  func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { print("FAIL", e); done = true }
}
let d = D(); wv.navigationDelegate = d
let url = URL(fileURLWithPath: root + "/Resources/chat/test.html")
var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
comps.query = "bare=1"
wv.loadFileURL(comps.url!, allowingReadAccessTo: URL(fileURLWithPath: root + "/Resources"))
let end = Date().addingTimeInterval(30)
while !d.done && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
print(d.done ? "OK" : "TIMEOUT")
