// Copyright (c) 2026 nadogaebal. All rights reserved. (LICENSE 참고)
// 메뉴 막대 앱: 단축키로 앱·폴더·단축어 실행, 오토클릭, 클릭·키 녹화 재생, 웹 요청(cURL) 직접 보내기.
import SwiftUI
import AppKit
import Carbon
import ServiceManagement

// MARK: 저장하는 것

enum Kind: String, Codable, CaseIterable, Identifiable {
    case open, shortcut, autoClick, record, play, request
    var id: String { rawValue }
    var label: String {
        switch self {
        case .open: "앱·폴더 열기"
        case .shortcut: "단축어 실행"
        case .autoClick: "오토클릭 시작/멈춤"
        case .record: "녹화 시작/끝"
        case .play: "녹화 재생/멈춤"
        case .request: "요청 보내기/멈춤"
        }
    }
}

struct Item: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: Kind = .open
    var target = ""          // open: 경로, shortcut: 단축어 이름
    var keyCode: UInt32? = nil
    var mods: UInt32 = 0     // Carbon 수식키
    var keyLabel = ""
}

// 녹화한 동작 하나. key가 있으면 키 입력, type이 있으면 그 마우스 동작(누름·뗌·끌기·스크롤, CGEventType 값),
// 둘 다 없으면 예전 녹화의 (x, y) 클릭. delay는 앞 동작과의 간격(초). 새 칸은 예전 저장값을 읽을 수 있게 옵셔널
struct Step: Codable {
    var delay = 0.0, x = 0.0, y = 0.0, right = false, key: UInt16? = nil, flags: UInt64 = 0
    var type: UInt32? = nil, dx: Int32? = nil, dy: Int32? = nil
}

struct ClickConfig: Codable { var interval = 100, count = 0, right = false, fixed = false, x = 0.0, y = 0.0 }
struct ReqConfig: Codable { var curl = "", at = "", count = 1, interval = 200 }

struct Saved: Codable {
    var items: [Item] = [
        Item(kind: .autoClick, keyCode: UInt32(kVK_ANSI_C), mods: UInt32(controlKey | optionKey), keyLabel: "C"),
        Item(kind: .record, keyCode: UInt32(kVK_ANSI_R), mods: UInt32(controlKey | optionKey), keyLabel: "R"),
        Item(kind: .play, keyCode: UInt32(kVK_ANSI_P), mods: UInt32(controlKey | optionKey), keyLabel: "P"),
        Item(kind: .request, keyCode: UInt32(kVK_ANSI_S), mods: UInt32(controlKey | optionKey), keyLabel: "S"),
    ]
    var click = ClickConfig()
    var steps: [Step] = []
    var playRepeat = 1
    var req = ReqConfig()
}

// MARK: 단축키 (Carbon: 손쉬운 사용 권한 없이도 됨)

let keyNames: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_LeftArrow: "←", kVK_RightArrow: "→",
    kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
    kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
    kVK_F11: "F11", kVK_F12: "F12",
]

func hotkeyText(_ i: Item) -> String {
    guard i.keyCode != nil else { return "단축키 없음" }
    var s = ""
    if i.mods & UInt32(controlKey) != 0 { s += "⌃" }
    if i.mods & UInt32(optionKey) != 0 { s += "⌥" }
    if i.mods & UInt32(shiftKey) != 0 { s += "⇧" }
    if i.mods & UInt32(cmdKey) != 0 { s += "⌘" }
    return s + i.keyLabel
}

func carbonMods(_ f: NSEvent.ModifierFlags) -> UInt32 {
    var m = 0
    if f.contains(.control) { m |= controlKey }
    if f.contains(.option) { m |= optionKey }
    if f.contains(.shift) { m |= shiftKey }
    if f.contains(.command) { m |= cmdKey }
    return UInt32(m)
}

var hotRefs: [EventHotKeyRef] = []
var hotItems: [UInt32: Item] = [:]
var hotRun: (@MainActor (Item) -> Void)?

func installHotKeyHandler() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
        var hk = EventHotKeyID()
        GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
        if let it = hotItems[hk.id] { MainActor.assumeIsolated { hotRun?(it) } }
        return noErr
    }, 1, &spec, nil, nil)
}

// 등록 못 한 항목 수를 돌려줌(다른 앱이 이미 쓰는 키 등)
func registerHotKeys(_ items: [Item]) -> Int {
    hotRefs.forEach { UnregisterEventHotKey($0) }
    hotRefs = []; hotItems = [:]
    var failed = 0
    for (n, it) in items.enumerated() {
        guard let k = it.keyCode else { continue }
        var ref: EventHotKeyRef?
        let id = UInt32(n + 1)
        if RegisterEventHotKey(k, it.mods, EventHotKeyID(signature: 0x4D43524F, id: id),
                               GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            hotRefs.append(ref); hotItems[id] = it
        } else { failed += 1 }
    }
    return failed
}

// MARK: cURL 읽기 (브라우저 개발자 도구의 "Copy as cURL")

func shellWords(_ s: String) -> [String] {
    var out: [String] = [], cur = "", has = false
    let c = Array(s)
    var i = 0
    func hex(_ n: Int) -> Character? {
        guard i + n < c.count, let v = UInt32(String(c[(i + 1)...(i + n)]), radix: 16), let u = Unicode.Scalar(v) else { return nil }
        i += n
        return Character(u)
    }
    while i < c.count {
        let ch = c[i]
        if ch == "\\", i + 1 < c.count {
            if !c[i + 1].isNewline { cur.append(c[i + 1]); has = true }
            i += 2; continue
        }
        if ch == "'" {
            i += 1
            while i < c.count, c[i] != "'" { cur.append(c[i]); i += 1 }
            i += 1; has = true; continue
        }
        if ch == "$", i + 1 < c.count, c[i + 1] == "'" {   // $'...' : 안에서 \n \' \uXXXX 등을 풂
            i += 2
            while i < c.count, c[i] != "'" {
                if c[i] == "\\", i + 1 < c.count {
                    i += 1
                    switch c[i] {
                    case "n": cur.append("\n")
                    case "t": cur.append("\t")
                    case "r": cur.append("\r")
                    case "u": if let h = hex(4) { cur.append(h) } else { cur.append("\\u") }
                    case "x": if let h = hex(2) { cur.append(h) } else { cur.append("\\x") }
                    case "\\", "'", "\"": cur.append(c[i])
                    default: cur.append("\\"); cur.append(c[i])
                    }
                } else { cur.append(c[i]) }
                i += 1
            }
            i += 1; has = true; continue
        }
        if ch == "\"" {
            i += 1
            while i < c.count, c[i] != "\"" {
                if c[i] == "\\", i + 1 < c.count, "\"\\$`".contains(c[i + 1]) { i += 1 }
                cur.append(c[i]); i += 1
            }
            i += 1; has = true; continue
        }
        if ch.isWhitespace {
            if has { out.append(cur); cur = ""; has = false }
            i += 1; continue
        }
        cur.append(ch); has = true; i += 1
    }
    if has { out.append(cur) }
    return out
}

func parseCurl(_ s: String) -> URLRequest? {
    let w = shellWords(s)
    guard w.first == "curl" else { return nil }
    var url: String?, method: String?, body: String?
    var headers: [(String, String)] = []
    var i = 1
    func next() -> String? { i += 1; return i < w.count ? w[i] : nil }
    while i < w.count {
        let a = w[i]
        switch a {
        case "-X", "--request": method = next()
        case "-H", "--header":
            if let h = next(), let c = h.firstIndex(of: ":") {
                headers.append((h[..<c].trimmingCharacters(in: .whitespaces),
                                h[h.index(after: c)...].trimmingCharacters(in: .whitespaces)))
            }
        case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode":
            if let d = next() { body = body.map { $0 + "&" + d } ?? d }
        case "-b", "--cookie": if let v = next() { headers.append(("Cookie", v)) }
        case "-A", "--user-agent": if let v = next() { headers.append(("User-Agent", v)) }
        case "-e", "--referer": if let v = next() { headers.append(("Referer", v)) }
        case "--url": url = next()
        case "-o", "--output", "-m", "--max-time", "--connect-timeout", "-u", "--user": _ = next()   // 값을 받는 옵션은 건너뜀
        default: if !a.hasPrefix("-"), url == nil { url = a }   // --compressed 같은 나머지 옵션은 무시
        }
        i += 1
    }
    guard let u = url.flatMap(URL.init(string:)), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return nil }
    var r = URLRequest(url: u, timeoutInterval: 15)
    r.httpMethod = (method ?? (body == nil ? "GET" : "POST")).uppercased()
    r.httpShouldHandleCookies = false
    // URLSession이 알아서 정하는 머리글은 뺌
    for (k, v) in headers where !["host", "content-length", "connection", "accept-encoding"].contains(k.lowercased()) {
        r.addValue(v, forHTTPHeaderField: k)
    }
    if let body {
        r.httpBody = Data(body.utf8)
        if r.value(forHTTPHeaderField: "Content-Type") == nil {
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
    }
    return r
}

// "20:00:00", "20:00:00.250", "20:00" → 오늘 그 시각
func parseTime(_ s: String, now: Date = Date()) -> Date? {
    let p = s.trimmingCharacters(in: .whitespaces).split(separator: ":").map(String.init)
    guard p.count == 2 || p.count == 3, let h = Int(p[0]), let m = Int(p[1]),
          let sec = p.count == 3 ? Double(p[2]) : 0, (0..<24).contains(h), (0..<60).contains(m), sec >= 0, sec < 60,
          let d = Calendar.current.date(bySettingHour: h, minute: m, second: Int(sec), of: now) else { return nil }
    return d.addingTimeInterval(sec - floor(sec))
}

func timeString(_ d: Date, ms: Int) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute, .second], from: d)
    return String(format: "%02d:%02d:%02d.%03d", c.hour!, c.minute!, c.second!, ms)
}

let session = URLSession(configuration: .ephemeral)

func send(_ r: URLRequest) async -> String {
    let t = Date()
    do {
        let (d, resp) = try await session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: d.prefix(300), as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
        // 로그인이 풀리면 대개 401·403을 주거나 로그인 쪽으로 넘김(URLSession은 넘긴 곳까지 따라감)
        var note = ""
        if [401, 403, 419, 440].contains(code) { note = " ⚠️ 로그인(쿠키)이 풀렸을 수 있음. 브라우저에서 다시 cURL 복사" }
        else if let u = resp.url, u.path != r.url?.path { note = " ⚠️ \(u.host ?? "")\(u.path)로 넘겨짐(로그인 쪽이면 쿠키가 풀린 것)" }
        return "\(code) · \(Int(Date().timeIntervalSince(t) * 1000))ms\(note) · \(text)"
    } catch { return "실패: \(error.localizedDescription)" }
}

// MARK: 마우스·키 보내기 (손쉬운 사용 권한 필요)

func mouseNow() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

func postClick(_ p: CGPoint, right: Bool) {
    let b: CGMouseButton = right ? .right : .left
    for t: CGEventType in right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: b)?.post(tap: .cghidEventTap)
    }
}

func postMouse(_ st: Step, _ t: CGEventType) {
    let p = CGPoint(x: st.x, y: st.y)
    if t == .scrollWheel {
        // 스크롤은 마우스 아래 창으로 가므로 먼저 그 자리로 옮김
        if mouseNow() != p { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: st.dy ?? 0, wheel2: st.dx ?? 0, wheel3: 0)?.post(tap: .cghidEventTap)
    } else {
        CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: st.right ? .right : .left)?.post(tap: .cghidEventTap)
    }
}

func postKey(_ code: UInt16, flags: UInt64) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        e?.flags = CGEventFlags(rawValue: flags)
        e?.post(tap: .cghidEventTap)
    }
}

// MARK: 앱의 상태와 동작

@MainActor final class Engine: ObservableObject {
    @Published var s: Saved {
        didSet {
            if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: "saved") }
            if s.items != oldValue.items, capturing == nil { registerAll() }
        }
    }
    @Published var clicking = false { didSet { onState?() } }
    @Published var recording = false { didSet { onState?() } }
    @Published var playing = false { didSet { onState?() } }
    @Published var sending = false { didSet { onState?() } }
    @Published var status = ""
    @Published var log: [String] = []
    @Published var shortcuts: [String] = []
    @Published var capturing: UUID?
    var onState: (@MainActor () -> Void)?

    private var clickTask, playTask, sendTask: Task<Void, Never>?
    private var recMon, keyMon, escMon: Any?
    private var lastStep = Date()
    private var rec: [Step] = []   // 녹화 중엔 여기 모았다가 끝날 때 저장(끌기는 동작이 많아 매번 저장하면 느림)

    init() {
        s = UserDefaults.standard.data(forKey: "saved").flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    var busy: Bool { clicking || recording || playing || sending }

    func registerAll() {
        let failed = registerHotKeys(s.items)
        if failed > 0 { status = "단축키 \(failed)개는 다른 곳에서 쓰는 중이라 등록 못 함" }
    }

    func run(_ it: Item) {
        switch it.kind {
        case .open:
            guard !it.target.isEmpty else { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: it.target))
        case .shortcut:
            guard !it.target.isEmpty else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            p.arguments = ["run", it.target]
            do { try p.run() } catch { status = "단축어 실행 실패: \(error.localizedDescription)" }
        case .autoClick: toggleClick()
        case .record: toggleRecord()
        case .play: togglePlay()
        case .request: toggleSend()
        }
    }

    func loadShortcuts() {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = ["list"]
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        shortcuts = out.split(separator: "\n").map(String.init).sorted()
    }

    // 단축키 정하기: 다음에 누르는 키를 잡음. Esc는 취소, Delete는 지움
    func captureKey(for id: UUID) {
        stopCapture()
        hotRefs.forEach { UnregisterEventHotKey($0) }   // 이미 쓰는 키도 다시 잡을 수 있게
        hotRefs = []
        capturing = id
        keyMon = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            MainActor.assumeIsolated { self?.gotKey(ev) }
            return nil
        }
    }

    private func gotKey(_ ev: NSEvent) {
        guard let id = capturing, let n = s.items.firstIndex(where: { $0.id == id }) else { stopCapture(); return }
        let code = Int(ev.keyCode), mods = carbonMods(ev.modifierFlags)
        let fkey = (keyNames[code] ?? "").hasPrefix("F")
        if code == kVK_Escape { stopCapture(); return }
        if code == kVK_Delete || code == kVK_ForwardDelete {
            s.items[n].keyCode = nil; stopCapture(); return
        }
        guard mods != 0 || fkey else { status = "⌘ ⌥ ⌃ ⇧ 중 하나와 같이 눌러 주세요 (F키는 혼자도 됨)"; return }
        s.items[n].keyCode = UInt32(code)
        s.items[n].mods = mods
        s.items[n].keyLabel = keyNames[code] ?? ev.charactersIgnoringModifiers?.uppercased() ?? "?"
        status = ""
        stopCapture()
    }

    func stopCapture() {
        if let m = keyMon { NSEvent.removeMonitor(m); keyMon = nil }
        if capturing != nil { capturing = nil; registerAll() }
    }

    private func trusted() -> Bool {
        let ok = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !ok { status = "시스템 설정 → 개인정보 보호 및 보안 → 손쉬운 사용에서 Macro를 켜 주세요" }
        else { watchEsc() }
        return ok
    }

    // 오토클릭·재생 중 Esc를 누르면 모두 멈춤
    private func watchEsc() {
        guard escMon == nil else { return }
        escMon = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == UInt16(kVK_Escape) { MainActor.assumeIsolated { self?.stopAll() } }
        }
    }

    func stopAll() {
        if clicking { toggleClick() }
        if playing { togglePlay() }
        if recording { toggleRecord() }
    }

    // delay: 설정 창 버튼으로 시작할 때 손을 옮길 시간(초)
    func toggleClick(delay: Double = 0) {
        if clickTask != nil { clickTask?.cancel(); clickTask = nil; clicking = false; status = "오토클릭 멈춤"; return }
        guard trusted() else { return }
        let c = s.click
        clicking = true
        status = delay > 0 ? "\(Int(delay))초 뒤 오토클릭 시작 (Esc로 멈춤)" : "오토클릭 중 (Esc로 멈춤)"
        clickTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            var n = 0
            while !Task.isCancelled, c.count == 0 || n < c.count {
                postClick(c.fixed ? CGPoint(x: c.x, y: c.y) : mouseNow(), right: c.right)
                n += 1
                try? await Task.sleep(for: .milliseconds(max(c.interval, 10)))
            }
            if !Task.isCancelled { clickTask = nil; clicking = false; status = "오토클릭 끝: \(n)번" }
        }
    }

    func pickFixedPoint() {
        status = "3초 안에 누를 곳에 마우스를 올려 두세요"
        Task {
            try? await Task.sleep(for: .seconds(3))
            let p = mouseNow()
            s.click.x = p.x; s.click.y = p.y; s.click.fixed = true
            status = "위치 정함: \(Int(p.x)), \(Int(p.y))"
        }
    }

    func toggleRecord() {
        if let m = recMon {
            NSEvent.removeMonitor(m); recMon = nil; recording = false
            s.steps = rec
            status = "녹화 끝: 동작 \(s.steps.count)개"
            return
        }
        guard trusted() else { return }
        if playing { togglePlay() }
        rec = []
        lastStep = Date()
        recording = true
        status = "녹화 중: 클릭·끌기·스크롤·키 입력을 기록함"
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                           .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown]
        recMon = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] ev in
            MainActor.assumeIsolated { self?.capture(ev) }
        }
    }

    private func capture(_ ev: NSEvent) {
        if ev.type == .keyDown && (ev.isARepeat || ev.keyCode == UInt16(kVK_Escape)) { return }
        guard let cg = ev.cgEvent else { return }
        var st = Step()
        if ev.type == .keyDown {
            st.key = ev.keyCode
            let keep: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
            st.flags = cg.flags.intersection(keep).rawValue
        } else {
            st.x = cg.location.x; st.y = cg.location.y; st.type = cg.type.rawValue
            st.right = [.rightMouseDown, .rightMouseUp, .rightMouseDragged].contains(ev.type)
            if ev.type == .scrollWheel {
                st.dy = Int32(cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
                st.dx = Int32(cg.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
                if st.dx == 0 && st.dy == 0 { return }
            }
        }
        let now = Date()
        st.delay = now.timeIntervalSince(lastStep)
        lastStep = now
        rec.append(st)
    }

    func togglePlay(delay: Double = 0) {
        if playTask != nil { playTask?.cancel(); playTask = nil; playing = false; status = "재생 멈춤"; return }
        guard !s.steps.isEmpty else { status = "녹화한 동작이 없음"; return }
        guard trusted() else { return }
        if recording { toggleRecord() }
        let steps = s.steps, times = s.playRepeat
        playing = true
        status = "재생 중 (Esc로 멈춤)"
        playTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            var n = 0
            var held: (Step, CGEventType)?   // 끌다가 멈추면 버튼이 눌린 채 남지 않게 뗌
            loop: while times == 0 || n < times {
                for st in steps {
                    try? await Task.sleep(for: .seconds(max(st.delay, 0)))
                    if Task.isCancelled { break loop }
                    if let k = st.key { postKey(k, flags: st.flags) }
                    else if let t = st.type.flatMap(CGEventType.init(rawValue:)) {
                        postMouse(st, t)
                        if t == .leftMouseDown { held = (st, .leftMouseUp) }
                        else if t == .rightMouseDown { held = (st, .rightMouseUp) }
                        else if t == .leftMouseUp || t == .rightMouseUp { held = nil }
                    }
                    else { postClick(CGPoint(x: st.x, y: st.y), right: st.right) }
                }
                n += 1
            }
            if let (st, up) = held { var u = st; (u.x, u.y) = (mouseNow().x, mouseNow().y); postMouse(u, up) }
            if !Task.isCancelled { playTask = nil; playing = false; status = "재생 끝: \(n)번" }
        }
    }

    func toggleSend() {
        if sendTask != nil { sendTask?.cancel(); sendTask = nil; sending = false; log.append("멈춤"); return }
        guard let r = parseCurl(s.req.curl) else {
            log = ["cURL을 읽지 못함. 개발자 도구 → 네트워크 → 요청 우클릭 → 'cURL로 복사'한 걸 붙여 넣어 주세요"]; return
        }
        // 서버에 무리를 주지 않게 횟수·간격을 묶어 둠
        let count = min(max(s.req.count, 1), 100), gap = max(s.req.interval, 50)
        var start: Date?
        if !s.req.at.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let d = parseTime(s.req.at) else { log = ["시각은 20:00:00 또는 20:00:00.250 꼴로 적어 주세요"]; return }
            guard d > Date() else { log = ["이미 지난 시각임"]; return }
            start = d
        }
        log = []
        sending = true
        sendTask = Task {
            // 기다리는 동안 App Nap이 타이머를 늦추지 않게 막음
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "예약 요청")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            if let start {
                log.append("\(start.formatted(date: .omitted, time: .standard))에 보내려고 기다리는 중")
                try? await Task.sleep(for: .seconds(start.timeIntervalSinceNow))
            }
            for n in 1...count {
                if Task.isCancelled { return }
                let at = Date().formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))
                Task { let res = await send(r); log.append("\(n)번 [\(at)] \(res)") }
                if n < count { try? await Task.sleep(for: .milliseconds(gap)) }
            }
            if !Task.isCancelled { sendTask = nil; sending = false }
        }
    }
}

// MARK: 설정 창

struct SettingsView: View {
    @ObservedObject var e: Engine
    var body: some View {
        VStack(spacing: 8) {
            TabView {
                HotkeysTab(e: e).tabItem { Text("단축키") }
                MouseTab(e: e).tabItem { Text("오토마우스") }
                RequestTab(e: e).tabItem { Text("요청 보내기") }
            }
            Text(e.status.isEmpty ? " " : e.status).font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .frame(width: 640, height: 500)
    }
}

struct HotkeysTab: View {
    @ObservedObject var e: Engine
    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach($e.s.items) { $it in
                    HStack {
                        Picker("", selection: $it.kind) { ForEach(Kind.allCases) { Text($0.label).tag($0) } }
                            .labelsHidden().frame(width: 170)
                        switch it.kind {
                        case .open:
                            Text(it.target.isEmpty ? "고르지 않음" : FileManager.default.displayName(atPath: it.target))
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            Button("고르기…") { if let p = choosePath() { it.target = p } }
                        case .shortcut:
                            Picker("", selection: $it.target) {
                                Text("단축어 고르기").tag("")
                                ForEach(e.shortcuts, id: \.self) { Text($0).tag($0) }
                            }.labelsHidden()
                        default: Spacer()
                        }
                        Button(e.capturing == it.id ? "키를 누르세요…" : hotkeyText(it)) { e.captureKey(for: it.id) }
                            .frame(width: 130)
                        Button { e.s.items.removeAll { $0.id == it.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
            }
            HStack {
                Button("+ 추가") { e.s.items.append(Item()) }
                Text("단축키 칸을 누르고 키를 누름 · Esc 취소 · Delete 지우기").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { e.loadShortcuts() }
    }

    func choosePath() -> String? {
        let p = NSOpenPanel()
        p.canChooseFiles = true; p.canChooseDirectories = true; p.treatsFilePackagesAsDirectories = false
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        return p.runModal() == .OK ? p.url?.path : nil
    }
}

struct MouseTab: View {
    @ObservedObject var e: Engine
    var body: some View {
        Form {
            Section("오토클릭") {
                TextField("간격(ms)", value: $e.s.click.interval, format: .number)
                TextField("횟수 (0이면 멈출 때까지)", value: $e.s.click.count, format: .number)
                Picker("버튼", selection: $e.s.click.right) { Text("왼쪽").tag(false); Text("오른쪽").tag(true) }
                Picker("위치", selection: $e.s.click.fixed) { Text("지금 마우스 위치").tag(false); Text("정한 위치").tag(true) }
                if e.s.click.fixed {
                    HStack {
                        Text("x \(Int(e.s.click.x)), y \(Int(e.s.click.y))")
                        Spacer()
                        Button("3초 뒤 마우스 위치로 정하기") { e.pickFixedPoint() }
                    }
                }
                Button(e.clicking ? "멈추기" : "3초 뒤 시작") { e.toggleClick(delay: e.clicking ? 0 : 3) }
            }
            Section("녹화 (클릭·끌기·스크롤·키 입력)") {
                Text("녹화한 동작 \(e.s.steps.count)개").foregroundStyle(.secondary)
                TextField("재생 횟수 (0이면 멈출 때까지)", value: $e.s.playRepeat, format: .number)
                HStack {
                    Button(e.recording ? "녹화 끝" : "녹화 시작") { e.toggleRecord() }
                    Button(e.playing ? "재생 멈춤" : "3초 뒤 재생") { e.togglePlay(delay: e.playing ? 0 : 3) }
                        .disabled(e.s.steps.isEmpty || e.recording)
                }
            }
            Text("오토클릭·재생 중에는 Esc로 멈춤. 처음 쓸 때 손쉬운 사용 권한을 켜야 함.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

// SwiftUI DatePicker는 macOS에서 초를 못 보여 줘서 NSDatePicker를 씀
struct TimeField: NSViewRepresentable {
    @Binding var date: Date
    func makeNSView(context: Context) -> NSDatePicker {
        let p = NSDatePicker()
        p.datePickerElements = .hourMinuteSecond
        p.datePickerStyle = .textFieldAndStepper
        p.target = context.coordinator; p.action = #selector(Coordinator.changed(_:))
        return p
    }
    func updateNSView(_ p: NSDatePicker, context: Context) {
        context.coordinator.date = $date
        if p.dateValue != date { p.dateValue = date }
    }
    func makeCoordinator() -> Coordinator { Coordinator(date: $date) }
    final class Coordinator: NSObject {
        var date: Binding<Date>
        init(date: Binding<Date>) { self.date = date }
        @objc func changed(_ p: NSDatePicker) { date.wrappedValue = p.dateValue }
    }
}

struct RequestTab: View {
    @ObservedObject var e: Engine
    var summary: String {
        guard let r = parseCurl(e.s.req.curl) else { return e.s.req.curl.isEmpty ? "" : "cURL을 읽지 못함" }
        let cookie = r.value(forHTTPHeaderField: "Cookie") == nil ? "쿠키 없음(로그인이 필요한 곳이면 실패함)" : "로그인 쿠키 들어 있음"
        return "\(r.httpMethod ?? "") \(r.url?.host ?? "")\(r.url?.path ?? "") · \(cookie)"
    }
    // 저장 형식은 그대로 "HH:mm:ss.SSS" 문자열(빈 값 = 바로 보냄). 화면만 시계 칸으로 보여 줌.
    var scheduled: Binding<Bool> {
        Binding(get: { !e.s.req.at.isEmpty }, set: { $0 ? setTime(next: 60) : (e.s.req.at = "") })
    }
    var time: Binding<Date> {
        Binding(get: { parseTime(e.s.req.at) ?? Date() }, set: { e.s.req.at = timeString($0, ms: ms.wrappedValue) })
    }
    var ms: Binding<Int> {
        Binding(get: { parseTime(e.s.req.at).map { Int(($0.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 1000).rounded()) % 1000 } ?? 0 },
                set: { e.s.req.at = timeString(time.wrappedValue, ms: min(max($0, 0), 999)) })
    }
    // 지금부터 sec초 뒤의 정각 분(초·ms는 0)
    func setTime(next sec: Double) {
        let d = Date().addingTimeInterval(sec)
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        e.s.req.at = String(format: "%02d:%02d:00.000", c.hour!, c.minute!)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("웹사이트 버튼이 서버로 보내는 요청을 그대로 보냄. 브라우저 개발자 도구(⌥⌘I) → 네트워크에서 버튼을 누를 때 생긴 요청을 우클릭 → 'cURL로 복사'해서 붙여 넣기.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $e.s.req.curl)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
            HStack {
                Toggle("시각 예약", isOn: scheduled)
                if scheduled.wrappedValue {
                    TimeField(date: time)
                    Text(".")
                    TextField("", value: ms, format: .number).frame(width: 44)
                    Text("ms")
                    Button("다음 정각 분") { setTime(next: 60) }
                } else {
                    Text("끄면 누르는 즉시 보냄").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("횟수")
                TextField("", value: $e.s.req.count, format: .number).frame(width: 50)
                Text("간격(ms)")
                TextField("", value: $e.s.req.interval, format: .number).frame(width: 60)
            }
            HStack {
                Button(e.sending ? "멈추기" : "보내기") { e.toggleSend() }
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text("로그인한 브라우저에서 복사하면 쿠키도 같이 들어옴. 쿠키는 시간이 지나면 풀리니 정한 시각 직전에 다시 복사하기. 횟수는 100번, 간격은 50ms까지. 시각은 내 맥 시계 기준.")
                .fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(e.log.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
        }
    }
}

// MARK: 메뉴 막대

@MainActor final class MenuAction: NSMenuItem {
    var act: () -> Void = {}
    convenience init(_ title: String, on: Bool = false, _ act: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.act = act; target = self; state = on ? .on : .off
    }
    @objc func fire() { act() }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let e = Engine()
    var item: NSStatusItem!
    var win: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        e.onState = { [unowned self] in updateIcon() }
        updateIcon()
        hotRun = { [unowned self] in e.run($0) }
        installHotKeyHandler()
        e.registerAll()
        if !UserDefaults.standard.bool(forKey: "launched") {
            UserDefaults.standard.set(true, forKey: "launched")
            try? SMAppService.mainApp.register()
            openSettings()
        }
    }

    func updateIcon() {
        let name = e.recording ? "record.circle.fill" : e.busy ? "cursorarrow.rays" : "cursorarrow.click.2"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Macro")
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        m.addItem(MenuAction("설정 열기…") { [unowned self] in openSettings() })
        m.addItem(.separator())
        m.addItem(MenuAction(e.clicking ? "오토클릭 멈춤" : "오토클릭 시작") { [unowned self] in e.toggleClick() })
        m.addItem(MenuAction(e.recording ? "녹화 끝" : "녹화 시작") { [unowned self] in e.toggleRecord() })
        m.addItem(MenuAction(e.playing ? "재생 멈춤" : "녹화 재생") { [unowned self] in e.togglePlay() })
        m.addItem(MenuAction(e.sending ? "요청 멈춤" : "요청 보내기") { [unowned self] in e.toggleSend() })
        m.addItem(.separator())
        let login = SMAppService.mainApp.status == .enabled
        m.addItem(MenuAction("로그인할 때 열기", on: login) {
            if login { try? SMAppService.mainApp.unregister() } else { try? SMAppService.mainApp.register() }
        })
        m.addItem(MenuAction("Macro 끝내기") { NSApp.terminate(nil) })
    }

    func openSettings() {
        if win == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Macro"
            w.contentView = NSHostingView(rootView: SettingsView(e: e))
            w.isReleasedWhenClosed = false
            w.center()
            win = w
        }
        NSApp.activate()
        win?.makeKeyAndOrderFront(nil)
    }
}

// MARK: 자체 점검: ./Macro --selftest

func selfTest() {
    let a = parseCurl(#"""
    curl 'https://ex.com/api/buy?id=7' \
      -H 'accept: */*' \
      -H $'x-note: it\'s é' \
      -b 'sid=abc; t=1' \
      --data-raw '{"seat":"A1"}' \
      --compressed
    """#)!
    precondition(a.url?.absoluteString == "https://ex.com/api/buy?id=7")
    precondition(a.httpMethod == "POST")
    precondition(a.value(forHTTPHeaderField: "x-note") == "it's é")
    precondition(a.value(forHTTPHeaderField: "Cookie") == "sid=abc; t=1")
    precondition(String(data: a.httpBody!, encoding: .utf8) == #"{"seat":"A1"}"#)
    let b = parseCurl(#"curl "http://ex.com/x" -X put -H "Host: ex.com" -H "a: \"q\"""#)!
    precondition(b.httpMethod == "PUT" && b.value(forHTTPHeaderField: "Host") == nil)
    precondition(b.value(forHTTPHeaderField: "a") == "\"q\"")
    precondition(parseCurl("curl https://ex.com")!.httpMethod == "GET")
    precondition(parseCurl("ls -la") == nil && parseCurl("curl file:///etc/passwd") == nil)
    let t = parseTime("20:05:09.250")!, c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: t)
    precondition(c.hour == 20 && c.minute == 5 && c.second == 9 && abs(Double(c.nanosecond!) / 1e9 - 0.25) < 0.001)
    precondition(timeString(parseTime("09:05:07.000")!, ms: 42) == "09:05:07.042")
    precondition(parseTime("25:00") == nil && parseTime("abc") == nil && parseTime("7:30") != nil)
    precondition(hotkeyText(Saved().items[0]) == "⌃⌥C")
    precondition(parseCurl("curl 'https://ex.com' -H 'cookie: a=1'")!.value(forHTTPHeaderField: "Cookie") == "a=1")
    // 예전 녹화(type 없음)도 읽히고, 새 칸은 저장했다 다시 읽어도 그대로
    let old = try! JSONDecoder().decode(Step.self, from: Data(#"{"delay":1,"x":5,"y":6,"right":false,"flags":0}"#.utf8))
    precondition(old.type == nil && old.x == 5)
    let sc = Step(type: CGEventType.scrollWheel.rawValue, dx: -3, dy: 40)
    let back = try! JSONDecoder().decode(Step.self, from: JSONEncoder().encode(sc))
    precondition(back.type.flatMap(CGEventType.init(rawValue:)) == .scrollWheel && back.dy == 40 && back.dx == -3)
    // SELFTEST_URL을 주면 실제로 보내 봄
    if let u = ProcessInfo.processInfo.environment["SELFTEST_URL"] {
        let done = DispatchSemaphore(value: 0)
        Task { print(await send(parseCurl("curl '\(u)' -b 'sid=abc' --data-raw 'k=v'")!)); done.signal() }
        done.wait()
    }
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    // 메뉴 막대 앱은 메인 메뉴가 없어 ⌘V·⌘C 등이 입력 칸에 안 감. 안 보이는 편집 메뉴로 단축키만 살림.
    let edit = NSMenu(title: "Edit")
    for (t, s, k) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
        edit.addItem(withTitle: t, action: Selector(s), keyEquivalent: k)
    }
    let main = NSMenu(), item = NSMenuItem()
    item.submenu = edit; main.addItem(item)
    NSApplication.shared.mainMenu = main
    NSApplication.shared.run()
}
