import SwiftUI
import WebKit

/// 对话在左、浏览器在右，中间的线可以拖
struct BrowserSplit: View {
    let session: ChatSession
    @ObservedObject var browser: BrowserModel
    @AppStorage("browserWidth") private var width = 640.0
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { g in
            let w = min(max(width, 340), max(340, g.size.width - 360))
            HStack(spacing: 0) {
                ChatView(session: session)
                if browser.shown {
                    Rectangle().fill(T.line).frame(width: 1)
                        .overlay {
                            Color.clear.frame(width: 9).contentShape(Rectangle())
                                .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
                                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { v in
                                        if dragStart == nil { dragStart = w }
                                        width = min(max((dragStart ?? w) - v.translation.width, 340), max(340, g.size.width - 360))
                                    }
                                    .onEnded { _ in dragStart = nil })
                        }
                        .zIndex(1)
                    BrowserPane(browser: browser).frame(width: w)
                }
            }
        }
        .background(T.paper)
        .background(WindowWidener(active: browser.shown))
    }
}

/// 打开浏览器时窗口太窄就自动拉宽，两边都看得清
private struct WindowWidener: NSViewRepresentable {
    let active: Bool
    final class V: NSView { var was = false }
    func makeNSView(context: Context) -> V { V() }
    func updateNSView(_ v: V, context: Context) {
        defer { v.was = active }
        guard active, !v.was else { return }
        DispatchQueue.main.async {
            guard let w = v.window, let s = w.screen?.visibleFrame, !w.styleMask.contains(.fullScreen), w.frame.width < 1360 else { return }
            var f = w.frame
            f.size.width = min(1360, s.width)
            f.origin.x = max(s.minX, min(f.origin.x, s.maxX - f.width))
            w.setFrame(f, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }
}

struct BrowserPane: View {
    @ObservedObject var browser: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(browser.tabs) { t in
                            TabChip(tab: t, selected: t.id == browser.current, select: { browser.current = t.id }, close: { browser.close(t) })
                        }
                    }
                }
                IconButton("plus", "新标签页（⌘T）") { browser.newTab(); browser.focusAddress += 1 }.keyboardShortcut("t")
                IconButton("xmark", "收起浏览器，网页会留着") { browser.shown = false }
            }
            .padding(.leading, 6).padding(.trailing, 8).frame(height: 36)
            .background(T.canvas)

            if let t = browser.tab {
                PageView(browser: browser, tab: t).id(t.id)
            } else {
                VStack { Button("新标签页") { browser.newTab(); browser.focusAddress += 1 }.buttonStyle(PrimaryButton()) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(T.paper)
    }
}

private struct IconButton: View {
    let icon: String, tip: String, action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    init(_ icon: String, _ tip: String, _ action: @escaping () -> Void) { self.icon = icon; self.tip = tip; self.action = action }
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: fs(12), weight: .medium))
                .foregroundStyle(enabled ? T.ink : T.muted.opacity(0.45))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover && enabled ? T.line.opacity(0.6) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }.help(tip).accessibilityLabel(tip)
    }
}

private struct TabChip: View {
    @ObservedObject var tab: BrowserTab
    let selected: Bool, select: () -> Void, close: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 4) {
            Text(tab.name).font(T.small).lineLimit(1).foregroundStyle(selected ? T.ink : T.muted)
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: fs(8), weight: .bold)).foregroundStyle(T.muted)
                    .frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .buttonStyle(.plain).opacity(hover || selected ? 1 : 0).help("关闭标签页").accessibilityLabel("关闭标签页")
        }
        .padding(.leading, 10).padding(.trailing, 5)
        .frame(width: 150, height: 27)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? T.paper : hover ? T.line.opacity(0.4) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: select).onHover { hover = $0 }.help(tab.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct PageView: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var tab: BrowserTab
    @State private var address = ""
    @FocusState private var editing: Bool
    @State private var askClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                IconButton("chevron.left", "后退") { tab.webView.goBack() }.disabled(!tab.canBack)
                IconButton("chevron.right", "前进") { tab.webView.goForward() }.disabled(!tab.canForward)
                IconButton(tab.loading ? "xmark" : "arrow.clockwise", tab.loading ? "停止加载" : "刷新（⌘R）") {
                    if tab.loading { tab.webView.stopLoading() } else { tab.reload() }
                }
                .keyboardShortcut("r").disabled(tab.url == nil)
                TextField("输入网址或搜索", text: $address)
                    .textFieldStyle(.plain).font(.system(size: fs(12.5))).foregroundStyle(T.ink)
                    .focused($editing)
                    .onSubmit { if let u = BrowserModel.url(from: address) { tab.load(u); editing = false } }
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 7).fill(T.sunk))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(editing ? T.accent : T.line, lineWidth: 1))
                    .padding(.horizontal, 4)
                Menu {
                    Button("用默认浏览器打开这一页") { if let u = tab.url { NSWorkspace.shared.open(u) } }.disabled(tab.url == nil)
                    Button("打开下载位置") { NSWorkspace.shared.open(browser.downloadFolder) }
                    Divider()
                    Button("退出所有网站的登录…") { askClear = true }
                } label: { Image(systemName: "ellipsis").font(.system(size: fs(12), weight: .medium)).foregroundStyle(T.ink) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26, height: 26).help("更多")
                Button("") { editing = true }.keyboardShortcut("l").opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
            .padding(.horizontal, 6).frame(height: 38)
            .overlay(alignment: .bottomLeading) {
                GeometryReader { g in
                    Rectangle().fill(T.accent).frame(width: g.size.width * tab.progress, height: 2)
                        .opacity(tab.loading ? 1 : 0)
                }
                .frame(height: 2)
            }
            Divider().overlay(T.line)

            ZStack(alignment: .bottom) {
                WebHost(webView: tab.webView)
                if let f = tab.failure { failure(f) }
                VStack(spacing: 8) {
                    if let d = browser.downloads.last { DownloadPill(item: d) { browser.downloads.removeAll { $0.id == d.id } } }
                    if let a = browser.activity { activity(a) }
                }
                .padding(.bottom, 14).padding(.horizontal, 14)
            }
        }
        .onAppear { address = tab.url?.absoluteString ?? ""; if browser.focusAddress > 0 && tab.url == nil { editing = true } }
        .onChange(of: tab.url) { _, u in if !editing { address = u?.absoluteString ?? "" } }
        .onChange(of: editing) { _, e in if !e { address = tab.url?.absoluteString ?? address } }
        .confirmationDialog("退出内置浏览器里所有网站的登录？", isPresented: $askClear) {
            Button("全部退出", role: .destructive) { browser.clearLogins() }
        } message: { Text("之后用到这些网站要重新登录。你日常用的浏览器不受影响。") }
    }

    /// Claude 正在做什么：浮在网页上，不挤动网页
    private func activity(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text("Claude " + text).font(.system(size: fs(12.5), weight: .medium)).lineLimit(1)
            Button { browser.session.interrupt() } label: {
                Text("停止").font(.system(size: fs(12.5), weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(T.onAccent.opacity(0.2))).contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(T.onAccent)
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
        .background(Capsule().fill(T.accent))
    }

    private func failure(_ text: String) -> some View {
        VStack(spacing: 14) {
            Text(text).font(T.body).foregroundStyle(T.ink).multilineTextAlignment(.center).frame(maxWidth: 360)
            HStack(spacing: 12) {
                if let h = tab.untrustedHost {
                    Button("仍然打开") { tab.trusted.insert(h); if let u = tab.url { tab.load(u) } }
                        .buttonStyle(.plain).foregroundStyle(T.err).font(.system(size: fs(13)))
                }
                Button("重新加载") { tab.reload() }.buttonStyle(PrimaryButton())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(T.paper)
    }
}

private struct DownloadPill: View {
    let item: BrowserDownload, close: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            switch item.state {
            case .running: ProgressView().controlSize(.small); Text("正在下载 " + item.name).lineLimit(1).truncationMode(.middle)
            case .done:
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Button("在访达中显示") { if let f = item.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                    .buttonStyle(.plain).foregroundStyle(T.accent)
            case .failed(let why): Text("\(item.name) 没下载成功：\(why)").foregroundStyle(T.err).lineLimit(2)
            }
            if item.state != .running {
                Button(action: close) { Image(systemName: "xmark").font(.system(size: fs(9), weight: .bold)).foregroundStyle(T.muted).padding(4) }
                    .buttonStyle(.plain).accessibilityLabel("关闭提示")
            }
        }
        .font(.system(size: fs(12.5))).foregroundStyle(T.ink)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9).fill(T.paper))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(T.line, lineWidth: 1))
    }
}

/// 把标签页的网页放进界面；切走时停到看不见的窗口里，网页不会被暂停
private struct WebHost: NSViewRepresentable {
    let webView: WKWebView
    final class Box: NSView {
        var web: WKWebView?
        override func layout() { 
            super.layout()
            guard let web, web.superview === self, bounds.width > 0 else { return }
            web.frame = bounds
            // 窄的时候网页缩小一点，按电脑版布局显示，不挤成一条
            let z = min(1, max(0.75, bounds.width / 1000))
            if abs(web.pageZoom - z) > 0.01 { web.pageZoom = z }
        }
    }
    func makeNSView(context: Context) -> Box { Box() }
    func updateNSView(_ b: Box, context: Context) {
        b.web = webView
        guard webView.superview !== b else { return }
        webView.removeFromSuperview()
        webView.frame = b.bounds
        b.addSubview(webView)
    }
    static func dismantleNSView(_ b: Box, coordinator: ()) {
        if let w = b.web, w.superview === b { BrowserParking.park(w) }
    }
}
