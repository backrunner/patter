import SwiftUI
import WebKit

/// Avoid cold-starting WebKit mid-navigation or on top of a pending
/// text-sharing prompt. Once mounted, changing subtitles must not reload it.
struct YouTubePanel: View {
    let video: YouTubeVideo
    let player: PracticePlayer
    let waitingForText: Bool
    @State private var mounted = false

    var body: some View {
        if mounted {
            YouTubeView(video: video, player: player)
        } else {
            Rectangle().fill(.black)
                .overlay { ProgressView().tint(.white) }
                .task(id: waitingForText) {
                    guard !waitingForText else { return }
                    do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
                    mounted = true
                }
        }
    }
}

/// The official embedded player exchanges play, seek, rate and clock events.
/// No video bytes or hidden caption tracks are read by Patter.
struct YouTubeView: UIViewRepresentable {
    let video: YouTubeVideo
    let player: PracticePlayer
    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "patter")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        player.attach(view)
        let origin = "https://" + (Bundle.main.bundleIdentifier ?? "app.patter.ios").lowercased()
        let initial = Int(max(0, min(player.time, 864000)))
        view.loadHTMLString(Self.html(video: video, origin: origin, start: initial), baseURL: URL(string: origin + "/"))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.player?.detach(view)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "patter")
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    static func html(video: YouTubeVideo, origin: String, start: Int) -> String {
        """
        <!doctype html><html>
        <head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body,#player{margin:0;height:100%;width:100%;background:#000;border:0}</style></head>
        <body><div id="player"></div>
        <script>
        var player;
        function send(data) { window.webkit.messageHandlers.patter.postMessage(data); }
        function rates(type) {
          send({type:type,rates:player.getAvailablePlaybackRates(),rate:player.getPlaybackRate()});
        }
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('player', {
            width:'100%',height:'100%',videoId:'\(video.id)',
            playerVars:{playsinline:1,controls:1,start:\(start),origin:'\(origin)'},
            events:{
              onReady:function(){
                rates('ready');
                window.setInterval(function(){
                  if (!document.hidden && player.getCurrentTime) {
                    // An unstarted or cued player reports zero, even for a
                    // saved exercise that starts several minutes in.
                    var state = player.getPlayerState();
                    if (state === -1 || state === 3 || state === 5) return;
                    send({type:'tick',time:player.getCurrentTime(),duration:player.getDuration(),
                          rate:player.getPlaybackRate(),playing:state===1});
                  }
                },110);
              },
              onStateChange:function(e){if (e.data===1 || e.data===5) rates('rates');},
              onPlaybackRateChange:function(){rates('rates');},
              onAutoplayBlocked:function(){send({type:'blocked'});},
              onError:function(e){send({type:'error',code:e.data});}
            }
          });
        }
        document.addEventListener('visibilitychange',function(){
          if (document.hidden && player && player.pauseVideo) player.pauseVideo();
        });
        </script><script src="https://www.youtube.com/iframe_api" onerror="send({type:'offline'})"></script></body></html>
        """
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        weak var player: PracticePlayer?
        init(player: PracticePlayer) { self.player = player }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let view = message.webView, let data = message.body as? Object else { return }
            player?.youtubeEvent(data, from: view)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            player?.youtubeUnavailable(webView, processTerminated: true)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.targetFrame?.isMainFrame == true, action.navigationType == .linkActivated {
                open(action.request.url)
                decisionHandler(.cancel)
            } else { decisionHandler(.allow) }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.navigationType == .linkActivated { open(action.request.url) }
            return nil
        }

        private func open(_ url: URL?) {
            guard let url, url.scheme == "https" else { return }
            UIApplication.shared.open(url)
        }
    }
}
