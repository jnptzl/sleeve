// SPDX-License-Identifier: GPL-3.0-or-later
// Now Playing Wallpaper — self-contained macOS menu bar app.
// Watches Apple Music and sets the desktop wallpaper to the current album cover,
// composited Apple-Music-style (sharp cover over a styled, color-matched background).
// Everything is in this one binary: Music reading (AppleScript), hi-res fetch
// (iTunes API), compositing (Core Image), wallpaper setting (NSWorkspace),
// settings (UserDefaults), and launch-at-login (SMAppService).

import AppKit
import CoreImage
import ServiceManagement

// MARK: - Settings keys

enum K {
    static let enabled = "enabled"
    static let coverScale = "coverScale"
    static let intensity = "intensity"
    static let style = "style"
    static let texture = "texture"
    static let original = "originalWallpaper"
}

let defaults = UserDefaults.standard
defaults.register(defaults: [
    K.enabled: true,
    K.coverScale: 0.82,
    K.intensity: 0.05,
    K.style: "blur",
    K.texture: "none",
])

// App name/version read from the bundle so renaming only touches Info.plist.
let appName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Now Playing Wallpaper"
let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"

// MARK: - Support directory

let fm = FileManager.default
let supportDir: URL = {
    let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sleeve", isDirectory: true)
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}()

// MARK: - AppleScript helpers

@discardableResult
func runAS(_ source: String) -> String? {
    var err: NSDictionary?
    guard let s = NSAppleScript(source: source) else { return nil }
    let r = s.executeAndReturnError(&err)
    if err != nil { return nil }
    return r.stringValue
}

func currentTrackKey() -> String {
    let src = """
    tell application "System Events"
        if not (exists process "Music") then return "NOT_RUNNING"
    end tell
    tell application "Music"
        set pstate to (player state as text)
        if pstate is not "playing" then return pstate
        try
            set k to (get artist of current track) & "|||" & (get album of current track) & "|||" & (get name of current track)
        on error
            return "NO_TRACK"
        end try
        return "PLAYING|||" & k
    end tell
    """
    return runAS(src) ?? "NOT_RUNNING"
}

func saveEmbeddedArtwork(to path: String) -> Bool {
    let src = """
    tell application "Music"
        set arts to artworks of current track
        if (count of arts) is 0 then return "NO_ART"
        set d to raw data of item 1 of arts
    end tell
    set f to open for access (POSIX file "\(path)") with write permission
    set eof f to 0
    write d to f
    close access f
    return "OK"
    """
    return runAS(src) == "OK"
}

// MARK: - hi-res artwork fetch (iTunes Search API)

func fetchHiRes(artist: String, album: String, to path: String) -> Bool {
    var comps = URLComponents(string: "https://itunes.apple.com/search")!
    comps.queryItems = [
        URLQueryItem(name: "term", value: "\(artist) \(album)"),
        URLQueryItem(name: "entity", value: "album"),
        URLQueryItem(name: "limit", value: "1"),
    ]
    guard let url = comps.url else { return false }

    let sem = DispatchSemaphore(value: 0)
    var ok = false
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: cfg)
    session.dataTask(with: url) { data, _, _ in
        defer { sem.signal() }
        guard let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]],
              let first = results.first,
              let art100 = first["artworkUrl100"] as? String else { return }
        // upgrade the size token (…/100x100bb.jpg -> …/3000x3000bb.jpg)
        let hi = art100.replacingOccurrences(
            of: #"/\d{2,5}x\d{2,5}bb"#, with: "/3000x3000bb",
            options: .regularExpression)
        guard let hiURL = URL(string: hi),
              let img = try? Data(contentsOf: hiURL), !img.isEmpty else { return }
        do { try img.write(to: URL(fileURLWithPath: path)); ok = true } catch {}
    }.resume()
    sem.wait()
    return ok
}

// MARK: - compositor (Core Image)

let ciCtx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

func renderWallpaper(coverPath: String, W: Int, H: Int,
                     scale: Double, intensity: Double,
                     style: String, texture: String) -> URL? {
    guard let src = CIImage(contentsOf: URL(fileURLWithPath: coverPath)) else { return nil }
    let canvas = CGRect(x: 0, y: 0, width: W, height: H)
    let se = src.extent
    let cw = CGFloat(W), ch = CGFloat(H)
    let m = CGFloat(min(W, H))
    let bgCenter = CIVector(x: cw / 2, y: ch / 2)

    func centered(_ img: CIImage, in rect: CGRect) -> CIImage {
        let e = img.extent
        return img.transformed(by: CGAffineTransform(translationX: rect.midX - e.midX,
                                                     y: rect.midY - e.midY))
    }

    // background: aspect-fill with overscan
    let fillScale = max(cw / se.width, ch / se.height) * 1.18
    var filled = src.transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale))
    filled = centered(filled, in: canvas).clampedToExtent()

    func styled(_ name: String, _ params: [String: Any]) -> CIImage {
        let f = CIFilter(name: name)!
        f.setValue(filled, forKey: kCIInputImageKey)
        for (k, v) in params { f.setValue(v, forKey: k) }
        return f.outputImage!.cropped(to: canvas)
    }

    var bg: CIImage
    var toneBright = -0.10
    var toneSat: CGFloat = 1.06
    switch style {
    case "frost", "glass":
        bg = styled("CIGaussianBlur", [kCIInputRadiusKey: m * CGFloat(intensity) * 1.25])
        toneBright = 0.07; toneSat = 0.70
    case "bokeh", "disc":
        bg = styled("CIDiscBlur", [kCIInputRadiusKey: m * CGFloat(intensity) * 0.6])
    case "zoom":
        bg = styled("CIZoomBlur", ["inputCenter": bgCenter, "inputAmount": m * CGFloat(intensity) * 0.5])
    case "crystal":
        bg = styled("CICrystallize", [kCIInputRadiusKey: m * CGFloat(intensity) * 0.5, "inputCenter": bgCenter])
    case "mosaic":
        bg = styled("CIPixellate", [kCIInputScaleKey: m * CGFloat(intensity) * 0.55, "inputCenter": bgCenter])
    default:
        bg = styled("CIGaussianBlur", [kCIInputRadiusKey: m * CGFloat(intensity)])
    }

    let tone = CIFilter(name: "CIColorControls")!
    tone.setValue(bg, forKey: kCIInputImageKey)
    tone.setValue(toneBright, forKey: "inputBrightness")
    tone.setValue(toneSat, forKey: "inputSaturation")
    bg = tone.outputImage!.cropped(to: canvas)

    // texture overlay
    switch texture {
    case "grain", "noise":
        let colored = (texture == "noise")
        var n = CIFilter(name: "CIRandomGenerator")!.outputImage!
        if !colored { n = n.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0]) }
        let g = min(1.0, intensity * 8.0)
        let bias = 0.5 * (1 - g)
        let scaled = n.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: g, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: g, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)])
        bg = scaled.applyingFilter("CIOverlayBlendMode",
            parameters: [kCIInputBackgroundImageKey: bg]).cropped(to: canvas)
    case "pixelate", "pixel":
        bg = bg.clampedToExtent().applyingFilter("CIPixellate", parameters: [
            kCIInputScaleKey: m * CGFloat(intensity) * 0.25, "inputCenter": bgCenter]).cropped(to: canvas)
    default:
        break
    }

    // foreground cover
    let target = m * CGFloat(scale)
    let fitScale = target / max(se.width, se.height)
    var fg = src.transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
    fg = centered(fg, in: canvas)

    // soft drop shadow
    let black = CIFilter(name: "CIColorMatrix")!
    black.setValue(fg, forKey: kCIInputImageKey)
    black.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputRVector")
    black.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputGVector")
    black.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBVector")
    black.setValue(CIVector(x: 0, y: 0, z: 0, w: 0.55), forKey: "inputAVector")
    let sf = CIFilter(name: "CIGaussianBlur")!
    sf.setValue(black.outputImage!, forKey: kCIInputImageKey)
    sf.setValue(m * 0.012, forKey: kCIInputRadiusKey)
    var shadow = sf.outputImage!
    shadow = shadow.transformed(by: CGAffineTransform(translationX: 0, y: -m * 0.012))

    let comp = fg.composited(over: shadow.composited(over: bg)).cropped(to: canvas)
    guard let cg = ciCtx.createCGImage(comp, from: canvas) else { return nil }
    let rep = NSBitmapImageRep(cgImage: cg)
    guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else { return nil }
    let out = supportDir.appendingPathComponent("cover_\(Int(Date().timeIntervalSince1970))_\(renderCounter).jpg")
    renderCounter += 1
    do { try data.write(to: out); return out } catch { return nil }
}

var renderCounter = 0

// MARK: - wallpaper

func setWallpaper(_ url: URL) {
    for screen in NSScreen.screens {
        try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
    }
}

func currentWallpaperPath() -> String? {
    guard let screen = NSScreen.main ?? NSScreen.screens.first else { return nil }
    return NSWorkspace.shared.desktopImageURL(for: screen)?.path
}

// Menu-bar glyph: a record (filled circle) on a sleeve (rounded square outline).
func makeMenuBarIcon() -> NSImage {
    let s: CGFloat = 18
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    NSColor.black.set()
    let inset: CGFloat = 1.5
    let frame = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2*inset, height: s - 2*inset),
                             xRadius: 2.5, yRadius: 2.5)
    frame.lineWidth = 1.6
    frame.stroke()
    let d: CGFloat = 7
    NSBezierPath(ovalIn: NSRect(x: (s - d) / 2, y: (s - d) / 2, width: d, height: d)).fill()
    img.unlockFocus()
    img.isTemplate = true   // adapts to light/dark menu bar
    return img
}

// MARK: - Engine

final class Engine {
    private let q = DispatchQueue(label: "engine")
    private var busy = false
    private var lastKey = ""
    private var mode = "idle"          // idle | cover
    private var lastSrc: String?
    private var lastSig = ""
    private(set) var status = "Now Playing Wallpaper"

    var onStatus: ((String) -> Void)?

    func kick() {
        q.async { [weak self] in self?.work() }
    }

    private func setStatus(_ s: String) {
        status = s
        DispatchQueue.main.async { [weak self] in self?.onStatus?(s) }
    }

    private func canvasSize() -> (Int, Int) {
        // 16:9 at a generous height that covers the largest screen
        var maxH = 1600
        for s in NSScreen.screens {
            maxH = max(maxH, Int(s.frame.height * (s.backingScaleFactor)))
        }
        let h = min(maxH, 2880)
        return (Int(Double(h) * 16.0 / 9.0), h)
    }

    private func render(_ src: String) {
        let d = UserDefaults.standard
        let (w, h) = canvasSize()
        if let url = renderWallpaper(coverPath: src, W: w, H: h,
                                     scale: d.double(forKey: K.coverScale),
                                     intensity: d.double(forKey: K.intensity),
                                     style: d.string(forKey: K.style) ?? "blur",
                                     texture: d.string(forKey: K.texture) ?? "none") {
            setWallpaper(url)
            lastSrc = src
            cleanup(keep: url)
        }
    }

    private func cleanup(keep: URL) {
        guard let files = try? fm.contentsOfDirectory(at: supportDir,
                includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let imgs = files.filter { $0.lastPathComponent.hasPrefix("cover_") || $0.lastPathComponent.hasPrefix("raw_") }
        let sorted = imgs.sorted {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)!
            > (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)!
        }
        for f in sorted.dropFirst(4) where f != keep && f.path != lastSrc { try? fm.removeItem(at: f) }
    }

    private func restoreOriginal() {
        if let p = UserDefaults.standard.string(forKey: K.original) {
            setWallpaper(URL(fileURLWithPath: p))
        }
    }

    private func work() {
        if busy { return }
        busy = true
        defer { busy = false }

        let d = UserDefaults.standard
        if !d.bool(forKey: K.enabled) {
            if mode == "cover" { restoreOriginal(); mode = "idle"; lastKey = "" }
            setStatus("Album art wallpaper: Off")
            return
        }

        // settings changed -> re-render current cover (works while paused too)
        let sig = "\(d.double(forKey: K.coverScale))|\(d.double(forKey: K.intensity))|\(d.string(forKey: K.style) ?? "")|\(d.string(forKey: K.texture) ?? "")"
        if sig != lastSig {
            lastSig = sig
            if mode == "cover", let s = lastSrc, fm.fileExists(atPath: s) { render(s) }
        }

        let state = currentTrackKey()
        if state.hasPrefix("PLAYING|||") {
            let key = String(state.dropFirst(10))
            if key != lastKey || mode != "cover" {
                if mode == "idle", d.string(forKey: K.original) == nil,
                   let cur = currentWallpaperPath(), !cur.hasPrefix(supportDir.path) {
                    d.set(cur, forKey: K.original)
                }
                let parts = key.components(separatedBy: "|||")
                let artist = parts.indices.contains(0) ? parts[0] : ""
                let album = parts.indices.contains(1) ? parts[1] : ""
                let raw = supportDir.appendingPathComponent("raw_\(Int(Date().timeIntervalSince1970)).img").path
                var got: String?
                if fetchHiRes(artist: artist, album: album, to: raw) { got = raw }
                else if saveEmbeddedArtwork(to: raw) { got = raw }
                if let g = got {
                    render(g)
                    lastKey = key
                    mode = "cover"
                    setStatus("♪  \(artist) — \(album)")
                }
            }
        } else {
            // paused / stopped / not running -> keep the current cover up
            setStatus(mode == "cover" ? "Music paused" : "Now Playing Wallpaper")
        }
    }
}

// MARK: - Menu bar UI

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let engine = Engine()
    var timer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        if let b = item.button {
            b.image = makeMenuBarIcon()
        }
        menu.delegate = self
        item.menu = menu
        engine.onStatus = { [weak self] s in self?.item.button?.toolTip = s }
        rebuild()
        engine.kick()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in self?.engine.kick() }

        // On first run, start at login automatically (matches the old behavior;
        // can be turned off from the menu).
        if !defaults.bool(forKey: "didSetupLogin") {
            defaults.set(true, forKey: "didSetupLogin")
            try? SMAppService.mainApp.register()
        }
        // One-time: refresh the login-item registration so its label matches the
        // current app name (e.g. after a rename).
        if !defaults.bool(forKey: "loginRefreshed_v2") {
            defaults.set(true, forKey: "loginRefreshed_v2")
            if SMAppService.mainApp.status == .enabled {
                try? SMAppService.mainApp.unregister()
                try? SMAppService.mainApp.register()
            }
        }
    }

    func menuNeedsUpdate(_ m: NSMenu) { rebuild() }

    private func radio(_ title: String, _ key: String, _ current: String, _ value: String, _ sel: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        mi.target = self; mi.representedObject = value
        mi.state = (current == value) ? .on : .off
        return mi
    }

    private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

    func rebuild() {
        let d = UserDefaults.standard
        menu.removeAllItems()

        let head = NSMenuItem(title: engine.status, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Album Art Wallpaper", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = d.bool(forKey: K.enabled) ? .on : .off
        menu.addItem(toggle)

        // Cover Size
        let sizeItem = NSMenuItem(title: "Cover Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let curScale = d.double(forKey: K.coverScale)
        for (label, val) in [("Small", 0.65), ("Medium", 0.82), ("Large", 0.95)] {
            let mi = NSMenuItem(title: label, action: #selector(setScale(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = val
            mi.state = near(curScale, val) ? .on : .off
            sizeMenu.addItem(mi)
        }
        sizeItem.submenu = sizeMenu; menu.addItem(sizeItem)

        // Background Style
        let styleItem = NSMenuItem(title: "Background Style", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        let curStyle = d.string(forKey: K.style) ?? "blur"
        for (label, val) in [("Blur", "blur"), ("Frosted Glass", "frost"), ("Bokeh", "bokeh"),
                             ("Zoom", "zoom"), ("Crystal", "crystal"), ("Mosaic", "mosaic")] {
            styleMenu.addItem(radio(label, K.style, curStyle, val, #selector(setStyle(_:))))
        }
        styleItem.submenu = styleMenu; menu.addItem(styleItem)

        // Texture
        let texItem = NSMenuItem(title: "Texture", action: nil, keyEquivalent: "")
        let texMenu = NSMenu()
        let curTex = d.string(forKey: K.texture) ?? "none"
        for (label, val) in [("None", "none"), ("Grain", "grain"), ("Noise", "noise"), ("Pixelate", "pixelate")] {
            texMenu.addItem(radio(label, K.texture, curTex, val, #selector(setTexture(_:))))
        }
        texItem.submenu = texMenu; menu.addItem(texItem)

        // Effect Amount
        let amtItem = NSMenuItem(title: "Effect Amount", action: nil, keyEquivalent: "")
        let amtMenu = NSMenu()
        let curAmt = d.double(forKey: K.intensity)
        for (label, val) in [("Light", 0.03), ("Medium", 0.05), ("Heavy", 0.08)] {
            let mi = NSMenuItem(title: label, action: #selector(setAmount(_:)), keyEquivalent: "")
            mi.target = self; mi.representedObject = val
            mi.state = near(curAmt, val) ? .on : .off
            amtMenu.addItem(mi)
        }
        amtItem.submenu = amtMenu; menu.addItem(amtItem)

        menu.addItem(.separator())

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)

        let about = NSMenuItem(title: "About \(appName)", action: #selector(showAbout), keyEquivalent: "")
        about.target = self; menu.addItem(about)

        let quit = NSMenuItem(title: "Quit \(appName)", action: #selector(quit), keyEquivalent: "q")
        quit.target = self; menu.addItem(quit)
    }

    private func apply() { engine.kick() }

    @objc func toggleEnabled() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: K.enabled), forKey: K.enabled); apply()
    }
    @objc func setScale(_ s: NSMenuItem) {
        if let v = s.representedObject as? Double { UserDefaults.standard.set(v, forKey: K.coverScale); apply() }
    }
    @objc func setAmount(_ s: NSMenuItem) {
        if let v = s.representedObject as? Double { UserDefaults.standard.set(v, forKey: K.intensity); apply() }
    }
    @objc func setStyle(_ s: NSMenuItem) {
        if let v = s.representedObject as? String { UserDefaults.standard.set(v, forKey: K.style); apply() }
    }
    @objc func setTexture(_ s: NSMenuItem) {
        if let v = s.representedObject as? String { UserDefaults.standard.set(v, forKey: K.texture); apply() }
    }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSSound.beep() }
    }
    @objc func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let credits = NSAttributedString(
            string: "Sets your desktop wallpaper to the cover of the album you're playing in Apple Music — composited with a color-matched background.\n\nby 0xjean",
            attributes: [.font: NSFont.systemFont(ofSize: 11),
                         .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: appName,
            .applicationVersion: appVersion,
            .credits: credits,
        ])
    }

    @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = AppController()
app.delegate = controller
app.run()
