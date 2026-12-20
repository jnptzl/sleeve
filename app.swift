// SPDX-License-Identifier: GPL-3.0-or-later
// Sleeve — self-contained macOS menu bar app.
// Watches Apple Music and sets the desktop wallpaper to the current album cover,
// composited Apple-Music-style (sharp cover over a styled, color-matched background).
// Everything is in this one binary: Music reading (playerInfo notifications, with
// AppleScript for the first read and embedded artwork), hi-res fetch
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
let appName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Sleeve"
let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"

// MARK: - Support directory

let fm = FileManager.default
let supportDir: URL = {
    let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sleeve", isDirectory: true)
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}()

// MARK: - Now Playing

let musicBundleID = "com.apple.Music"

/// What Music is doing right now. `albumKey` identifies the cover: it's the same for
/// every track on an album, so moving to the next song doesn't refetch or re-render.
struct NowPlaying: Equatable {
    var playing: Bool
    var artist = ""
    var album = ""

    var albumKey: String { "\(artist)|||\(album)" }
}

/// Checks the running-apps list instead of asking System Events, so it needs no
/// permission and never launches Music.
func musicIsRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: musicBundleID).isEmpty
}

@discardableResult
func runAS(_ source: String) -> String? {
    var err: NSDictionary?
    guard let s = NSAppleScript(source: source) else { return nil }
    let r = s.executeAndReturnError(&err)
    if err != nil { return nil }
    return r.stringValue
}

/// Prefers the album artist so compilations resolve to one album, not one per artist.
func pickArtist(albumArtist: String?, artist: String?) -> String {
    let aa = (albumArtist ?? "").trimmingCharacters(in: .whitespaces)
    return aa.isEmpty ? (artist ?? "") : aa
}

/// Asks Music directly: at launch, after wake, and when a track starts (the playerInfo
/// notification has no album artist). Returns nil if Music couldn't be asked, e.g.
/// the user declined the permission to control it.
func queryNowPlaying() -> NowPlaying? {
    guard musicIsRunning() else { return NowPlaying(playing: false) }
    let src = """
    tell application "Music"
        if (player state as text) is not "playing" then return "STOPPED"
        try
            set t to current track
            return "PLAYING|||" & (album artist of t) & "|||" & (artist of t) & "|||" & (album of t)
        on error
            return "STOPPED"
        end try
    end tell
    """
    guard let r = runAS(src) else { return nil }
    let p = r.components(separatedBy: "|||")
    guard r.hasPrefix("PLAYING|||"), p.count >= 4 else { return NowPlaying(playing: false) }
    return NowPlaying(playing: true, artist: pickArtist(albumArtist: p[1], artist: p[2]), album: p[3])
}

/// Reads the `com.apple.Music.playerInfo` notification Music posts on every change.
/// It carries the track artist but not the album artist, so `Engine.update` asks Music
/// for that and uses this only as a fallback. Returns nil when it says "playing" but
/// carries no album (some radio and streams).
func nowPlaying(fromPlayerInfo info: [AnyHashable: Any]) -> NowPlaying? {
    guard (info["Player State"] as? String) == "Playing" else { return NowPlaying(playing: false) }
    let album = (info["Album"] as? String) ?? ""
    if album.isEmpty { return nil }
    return NowPlaying(playing: true,
                      artist: pickArtist(albumArtist: info["Album Artist"] as? String,
                                         artist: info["Artist"] as? String),
                      album: album)
}

func saveEmbeddedArtwork(to path: String) -> Bool {
    guard musicIsRunning() else { return false }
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

let http: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 10
    cfg.timeoutIntervalForResource = 30
    return URLSession(configuration: cfg)
}()

func syncGet(_ url: URL) -> Data? {
    let sem = DispatchSemaphore(value: 0)
    var out: Data?
    http.dataTask(with: url) { data, resp, _ in
        if let r = resp as? HTTPURLResponse, (200..<300).contains(r.statusCode) { out = data }
        sem.signal()
    }.resume()
    sem.wait()
    return out
}

/// Folds case, accents and width, drops edition tags like "(Deluxe Edition)",
/// "[Remastered]", " - EP" / " - Single", and keeps only letters and digits.
func normalizeTitle(_ s: String) -> String {
    var t = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    // Only edition tags: "(Blue Album)" and "(Teal Album)" are different records.
    t = t.replacingOccurrences(
        of: #"\s*[\(\[][^\)\]]*\b(deluxe|remaster(ed)?|edition|expanded|anniversary|bonus|version|reissue|explicit|clean)\b[^\)\]]*[\)\]]"#,
        with: "", options: .regularExpression)
    t = t.replacingOccurrences(
        of: #"\s+-\s+(ep|single|.*\b(deluxe|remaster(ed)?|edition|expanded|anniversary|version)\b.*)\s*$"#,
        with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: "&", with: "and")
    let kept = t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
    let joined = String(String.UnicodeScalarView(kept))
    return joined.isEmpty ? s.lowercased() : joined
}

/// Scores one iTunes result against what's playing; 0 means "not this album".
/// The album must match after normalizing (an exact title scores higher, so the
/// edition you're playing beats its deluxe sibling) and so must the artist, unless
/// Music gave us none.
func matchScore(artist: String, album: String, resultArtist: String, resultAlbum: String) -> Int {
    var score = 0
    if resultAlbum.caseInsensitiveCompare(album) == .orderedSame { score += 3 }
    else if normalizeTitle(resultAlbum) == normalizeTitle(album) { score += 2 }
    else { return 0 }

    if artist.isEmpty { return score }
    let a = normalizeTitle(artist), b = normalizeTitle(resultArtist)
    if a == b { score += 2 }
    else if !a.isEmpty, !b.isEmpty, a.contains(b) || b.contains(a) { score += 1 }
    else { return 0 }
    return score
}

/// Picks the best-matching result from an iTunes search response, or nil.
func bestArtworkURL(in results: [[String: Any]], artist: String, album: String) -> String? {
    var best: (score: Int, url: String)?
    for r in results {
        guard let art = r["artworkUrl100"] as? String,
              let rAlbum = r["collectionName"] as? String else { continue }
        let s = matchScore(artist: artist, album: album,
                           resultArtist: (r["artistName"] as? String) ?? "", resultAlbum: rAlbum)
        if s > 0, s > (best?.score ?? 0) { best = (s, art) }   // ties keep iTunes' order
    }
    return best?.url
}

/// Stores to search: this Mac's region first (many albums, e.g. Japanese ones, aren't
/// in the US store), then the US store, which has the most complete catalog.
let artworkStores: [String] = {
    let region = Locale.current.region?.identifier ?? "US"
    return region == "US" ? ["US"] : [region, "US"]
}()

/// Downloads the 3000×3000 cover for the matching album. Returns false, rather than
/// guessing, when no store has a match; the caller then uses Music's embedded artwork.
func fetchHiRes(artist: String, album: String, to path: String) -> Bool {
    for country in artworkStores {
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(album)"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = comps.url,
              let data = syncGet(url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]],
              let art100 = bestArtworkURL(in: results, artist: artist, album: album) else { continue }
        // upgrade the size token (…/100x100bb.jpg -> …/3000x3000bb.jpg)
        let hi = art100.replacingOccurrences(
            of: #"/\d{2,5}x\d{2,5}bb"#, with: "/3000x3000bb",
            options: .regularExpression)
        guard let hiURL = URL(string: hi), let img = syncGet(hiURL), !img.isEmpty else { continue }
        do { try img.write(to: URL(fileURLWithPath: path)); return true } catch { return false }
    }
    return false
}

// MARK: - artwork cache

/// Hi-res covers kept on disk by album, so replaying an album needs no download.
let artworkDir: URL = {
    let d = supportDir.appendingPathComponent("artwork", isDirectory: true)
    try? fm.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()
let artworkCacheLimit = 40

func cachedArtworkPath(for albumKey: String) -> String {
    // FNV-1a: a stable file name (Swift's hashValue changes between launches).
    var h: UInt64 = 0xcbf29ce484222325
    for b in albumKey.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return artworkDir.appendingPathComponent(String(format: "%016llx.img", h)).path
}

/// Keeps the most recently used covers and deletes the rest.
func pruneArtworkCache() {
    let keys: [URLResourceKey] = [.contentModificationDateKey]
    guard let files = try? fm.contentsOfDirectory(at: artworkDir, includingPropertiesForKeys: keys) else { return }
    func date(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
    }
    for f in files.sorted(by: { date($0) > date($1) }).dropFirst(artworkCacheLimit) {
        try? fm.removeItem(at: f)
    }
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
    private let q = DispatchQueue(label: "engine")   // serial: all state below lives on it
    private var now = NowPlaying(playing: false)
    private var shownKey = ""          // albumKey of the cover on screen
    private var failedKey = ""         // album whose artwork we already retried once
    private var mode = "idle"          // idle | cover
    private var lastSrc: String?
    private var lastSig = ""
    private(set) var status = appName  // main thread only

    var onStatus: ((String) -> Void)?

    /// New state from a Music notification. When a track is playing, ask Music for
    /// its album artist, so a guest-artist track ("Air & Beth Hirsch") keeps the album's
    /// cover; if Music can't be asked, go by the notification.
    func update(_ np: NowPlaying) {
        q.async { [weak self] in
            guard let self else { return }
            var np = np
            if np.playing, let asked = queryNowPlaying(), asked.playing, asked.album == np.album { np = asked }
            self.now = np
            self.work()
        }
    }

    /// Ask Music directly (at launch, after wake, or when a notification lacked details).
    func refresh() {
        q.async { [weak self] in self?.now = queryNowPlaying() ?? NowPlaying(playing: false); self?.work() }
    }

    /// Re-run with the state we have (after a settings change).
    func kick() {
        q.async { [weak self] in self?.work() }
    }

    private func setStatus(_ s: String) {
        DispatchQueue.main.async { [weak self] in
            self?.status = s
            self?.onStatus?(s)
        }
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
        let d = UserDefaults.standard
        if !d.bool(forKey: K.enabled) {
            if mode == "cover" { restoreOriginal(); mode = "idle"; shownKey = "" }
            setStatus("Album art wallpaper: Off")
            return
        }

        // settings changed -> re-render current cover (works while paused too)
        let sig = "\(d.double(forKey: K.coverScale))|\(d.double(forKey: K.intensity))|\(d.string(forKey: K.style) ?? "")|\(d.string(forKey: K.texture) ?? "")"
        if sig != lastSig {
            lastSig = sig
            if mode == "cover", let s = lastSrc, fm.fileExists(atPath: s) { render(s) }
        }

        guard now.playing else {
            // paused / stopped / not running -> keep the current cover up
            setStatus(mode == "cover" ? "Music paused" : appName)
            return
        }

        let np = now
        let key = np.albumKey
        if key == shownKey && mode == "cover" {   // next song, same album: nothing to do
            setStatus("♪  \(np.artist) — \(np.album)")
            return
        }

        if mode == "idle", d.string(forKey: K.original) == nil,
           let cur = currentWallpaperPath(), !cur.hasPrefix(supportDir.path) {
            d.set(cur, forKey: K.original)
        }

        var got: String?
        let cached = cachedArtworkPath(for: key)
        if fm.fileExists(atPath: cached) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: cached)   // mark as recently used
            got = cached
        } else if fetchHiRes(artist: np.artist, album: np.album, to: cached) {
            got = cached
            pruneArtworkCache()
        } else {
            let raw = supportDir.appendingPathComponent("raw_\(Int(Date().timeIntervalSince1970)).img").path
            if saveEmbeddedArtwork(to: raw) { got = raw }
        }

        if let g = got {
            render(g)
            shownKey = key
            failedKey = ""
            mode = "cover"
            setStatus("♪  \(np.artist) — \(np.album)")
        } else if failedKey != key {
            // No cover yet (offline, or Music still loading the track): try once more.
            failedKey = key
            q.asyncAfter(deadline: .now() + 20) { [weak self] in self?.work() }
        }
    }
}

// MARK: - Menu bar UI

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let engine = Engine()
    var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        if let b = item.button {
            b.image = makeMenuBarIcon()
        }
        menu.delegate = self
        item.menu = menu
        engine.onStatus = { [weak self] s in self?.item.button?.toolTip = s }
        rebuild()

        // Music posts this on every play / pause / track change, so there's no polling.
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            if let np = nowPlaying(fromPlayerInfo: note.userInfo ?? [:]) { self.engine.update(np) }
            else { self.engine.refresh() }
        })
        // Notifications sent while the Mac slept are lost; re-read after wake.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.engine.refresh() })
        engine.refresh()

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
