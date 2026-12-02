// Paste this entire file into a new Xcode iOS App project's ContentView.swift.
// The project's generated YourProjectNameApp.swift stays unchanged.
// Requires a real iPhone (CoreBluetooth does not run in iOS Simulator).
import SwiftUI
import CoreBluetooth
import UIKit
import CryptoKit
import UniformTypeIdentifiers

private enum BridgeUUID {
    static let service = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001000")
    static let title   = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001001")
    static let artist  = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001002")
    static let artwork = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001003")
    static let cache = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001004")
    static let ack = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001005")
    static let prefetch = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001006")
}

private struct PlaylistTrack: Codable {
    var title: String
    var artist: String
    var artworkURL: String?
}

private struct PlaylistManifest: Codable {
    var name: String
    var tracks: [PlaylistTrack]
}

final class ArtworkBridge: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "Starting Bluetooth..."
    @Published var title = ""
    @Published var artist = ""
    @Published var matchedSong = ""
    @Published var cover: UIImage?
    @Published var isConnected = false
    @Published var lastBLEUpdate = "No song data received from ESP32 yet"

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var artworkCharacteristic: CBCharacteristic?
    private var lookupWork: DispatchWorkItem?
    private var lookupID = 0
    private var packetQueue: [Data] = []
    private var packetIndex = 0
    private var artworkBytes = 0
    private var titleCharacteristic: CBCharacteristic?
    private var artistCharacteristic: CBCharacteristic?
    private var pendingJPEG: Data?
    private var pendingKey: UInt64 = 0
    private var cacheCharacteristic: CBCharacteristic?
    private var ackCharacteristic: CBCharacteristic?
    private var displayCacheKey: UInt64 = 0
    private var displayCacheHit = false
    private var fastTransfer = false
    private var fastNoResponse = false
    private var activeKey: UInt64 = 0
    private var transferToken: UInt16 = 0
    private var activeJPEG: Data?
    private var ackResult: Bool?
    private var ackTimeout: DispatchWorkItem?
    private var retried = false
    private var transferStart = Date()
    private var connectedArtworkReady = false
    @Published var cacheStatus = "Display cache not checked"
    private var networkTask: URLSessionDataTask?
    private var cacheKey = ""

    @Published var playlistName = "No playlist imported"
    @Published var playlistCount = 0
    @Published var prefetchStatus = "Radio prediction ready — play any song"
    @Published var radioMode = true { didSet { invalidatePrefetch(); schedulePrefetch() } }
    @Published var radioCandidates = 0
    private var radioKey: UInt64 = 0
    private var radioTracks: [PlaylistTrack] = []
    private var radioAttempted = false
    @Published var prefetchEnabled = true {
        didSet { invalidatePrefetch(); schedulePrefetch() }
    }
    @Published var lookAhead = 15 {
        didSet { invalidatePrefetch(); schedulePrefetch() }
    }
    @Published var prefetchSavedCount = 0
    private var playlist: PlaylistManifest?
    private var prefetchSupported = false
    private var foregroundSettled = false
    private var prefetchEpoch = 0
    private var prefetchTask: Task<Void, Never>?
    private var prefetchWork: DispatchWorkItem?
    private var prefetchSent: Set<UInt64> = []
    private var prefetchFailed: Set<UInt64> = []
    private var activePrefetch = false
    private var activePrefetchEpoch = 0
    private var activeLookupID = 0

    private func playlistURL() -> URL? {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        return root.appendingPathComponent("playlist-v11.json")
    }

    private func validatePlaylist(_ data: Data) throws -> PlaylistManifest {
        guard data.count <= 2_000_000 else { throw NSError(domain: "Playlist", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playlist file exceeds 2 MB"]) }
        let manifest = try JSONDecoder().decode(PlaylistManifest.self, from: data)
        let trim = CharacterSet(charactersIn: " \t\r\n\u{000B}\u{000C}")
        let tracks = manifest.tracks.prefix(500).compactMap { raw -> PlaylistTrack? in
            let t = raw.title.trimmingCharacters(in: trim)
            let a = raw.artist.trimmingCharacters(in: trim)
            guard !t.isEmpty, !a.isEmpty, t.utf8.count <= 200, a.utf8.count <= 200 else { return nil }
            return PlaylistTrack(title: t, artist: a, artworkURL: raw.artworkURL.flatMap { trustedArtworkURL($0)?.absoluteString })
        }
        guard !tracks.isEmpty else { throw NSError(domain: "Playlist", code: 2, userInfo: [NSLocalizedDescriptionKey: "No usable title/artist pairs"]) }
        return PlaylistManifest(name: String(manifest.name.prefix(160)), tracks: tracks)
    }

    private func applyPlaylist(_ manifest: PlaylistManifest) {
        invalidatePrefetch()
        playlist = manifest
        playlistName = manifest.name
        playlistCount = manifest.tracks.count
        prefetchSent.removeAll()
        prefetchFailed.removeAll()
        prefetchSavedCount = 0
        prefetchStatus = "Playlist ready. Play a song in order."
        schedulePrefetch()
    }

    private func restorePlaylist() {
        if let url = playlistURL(), let data = try? Data(contentsOf: url),
           let manifest = try? validatePlaylist(data) {
            applyPlaylist(manifest)
        }
    }

    func importPlaylist(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 2_000_000 {
                throw NSError(domain: "Playlist", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playlist file exceeds 2 MB"])
            }
            let manifest = try validatePlaylist(Data(contentsOf: url))
            guard let dest = playlistURL() else { throw NSError(domain: "Playlist", code: 3, userInfo: [NSLocalizedDescriptionKey: "App storage unavailable"]) }
            try JSONEncoder().encode(manifest).write(to: dest, options: .atomic)
            applyPlaylist(manifest)
        } catch {
            prefetchStatus = "Import failed: \(error.localizedDescription)"
        }
    }

    func clearPlaylist() {
        invalidatePrefetch()
        if let url = playlistURL() { try? FileManager.default.removeItem(at: url) }
        playlist = nil
        playlistName = "No playlist imported"
        playlistCount = 0
        prefetchSent.removeAll()
        prefetchFailed.removeAll()
        prefetchSavedCount = 0
        prefetchStatus = "Playlist removed (SD artwork retained)"
    }

    func retryPrefetch() {
        invalidatePrefetch()
        radioAttempted = false
        radioTracks = []
        prefetchSent.removeAll()
        prefetchFailed.removeAll()
        prefetchSavedCount = 0
        schedulePrefetch()
    }

    private func invalidatePrefetch() {
        prefetchEpoch += 1
        prefetchWork?.cancel()
        prefetchWork = nil
        prefetchTask?.cancel()
        prefetchTask = nil
    }

    private func foregroundReady() {
        foregroundSettled = true
        schedulePrefetch()
    }

    private func schedulePrefetch() {
        prefetchWork?.cancel()
        guard prefetchEnabled, radioMode || playlist != nil else { return }
        guard isConnected, prefetchSupported, ackCharacteristic?.isNotifying == true else {
            prefetchStatus = "Requires v11 display firmware and mounted microSD"
            return
        }
        guard foregroundSettled, packetQueue.isEmpty, pendingJPEG == nil, prefetchTask == nil else { return }
        let epoch = prefetchEpoch
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.prefetchEpoch == epoch else { return }
            self.prefetchWork = nil
            self.startPrefetch()
        }
        prefetchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private func startPrefetch() {
        guard prefetchEnabled, prefetchSupported, isConnected, foregroundSettled,
              ackCharacteristic?.isNotifying == true, packetQueue.isEmpty,
              pendingJPEG == nil, prefetchTask == nil else { return }
        let current = trackKey()
        guard current != 0 else { return }
        if radioKey != current {
            radioKey = current
            radioTracks = []
            radioAttempted = false
            radioCandidates = 0
        }
        var following: [PlaylistTrack] = []
        if !radioMode, let manifest = playlist {
            let exact = manifest.tracks.firstIndex { trackKey(title: $0.title, artist: $0.artist) == current }
            let equivalent = manifest.tracks.indices.filter {
                clean(manifest.tracks[$0].title) == clean(title) && clean(manifest.tracks[$0].artist) == clean(artist)
            }
            guard let index = exact ?? (equivalent.count == 1 ? equivalent.first : nil) else {
                prefetchStatus = "Current track not matched in imported playlist"
                return
            }
            let end = min(manifest.tracks.count, index + 1 + max(1, min(25, lookAhead)))
            following = Array(manifest.tracks[(index + 1)..<end])
        } else if radioMode {
            if !radioAttempted {
                let epoch = prefetchEpoch
                let seedTitle = title, seedArtist = artist
                prefetchStatus = "Finding related radio tracks…"
                prefetchTask = Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    let candidates = await self.predictRadio(title: seedTitle, artist: seedArtist)
                    guard !Task.isCancelled, self.prefetchEpoch == epoch else { return }
                    self.prefetchTask = nil
                    self.radioAttempted = true
                    self.radioTracks = candidates
                    self.radioCandidates = candidates.count
                    self.prefetchStatus = candidates.isEmpty ? "Radio unavailable — current artwork still works" : "Found \(candidates.count) predicted tracks"
                    self.schedulePrefetch()
                }
                return
            }
            following = Array(radioTracks.prefix(max(1, min(25, lookAhead))))
        }
        following = following.filter { trackKey(title: $0.title, artist: $0.artist) != current }
        guard let next = following.first(where: {
            let k = trackKey(title: $0.title, artist: $0.artist)
            return k != 0 && !prefetchSent.contains(k) && !prefetchFailed.contains(k)
        }) else {
            let hits = Set(following.map { trackKey(title: $0.title, artist: $0.artist) }).intersection(prefetchSent).count
            let misses = Set(following.map { trackKey(title: $0.title, artist: $0.artist) }).intersection(prefetchFailed).count
            prefetchStatus = following.isEmpty ? (radioMode ? "No radio candidates available" : "End of playlist") : "\(hits) candidate covers saved" + (misses > 0 ? " · \(misses) unavailable" : "")
            return
        }
        let key = trackKey(title: next.title, artist: next.artist)
        let epoch = prefetchEpoch
        prefetchStatus = "Preparing: \(next.title)"
        prefetchTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            let data = await self.fetchPrefetchArtwork(next)
            guard !Task.isCancelled, self.prefetchEpoch == epoch else { return }
            self.prefetchTask = nil
            guard self.foregroundSettled, self.packetQueue.isEmpty, self.pendingJPEG == nil,
                  self.prefetchSupported, self.prefetchEnabled, self.isConnected else {
                self.schedulePrefetch()
                return
            }
            guard let data = data else {
                self.prefetchFailed.insert(key)
                self.schedulePrefetch()
                return
            }
            self.retried = false
            self.beginTransfer(data, key: key, reliable: false, prefetch: true)
        }
    }

    // Unofficial public YouTube Music web catalog. No account tokens or cookies.
    // Generates a separate radio queue, not the iPhone's live queue.
    @MainActor private func radioRequest(_ endpoint: String, fields: [String: Any]) async -> [String: Any]? {
        guard !Task.isCancelled, ["search","next"].contains(endpoint),
              let url = URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        var body = fields
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyyyMMdd"
        body["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.\(date.string(from: Date())).01.00", "hl": "en", "gl": "US"]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data,response) = try? await session.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode), data.count < 5_000_000,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String:Any] else { return nil }
        return object
    }

    private func radioNodes(_ object: Any, named key: String, depth: Int = 0) -> [[String: Any]] {
        guard depth < 48 else { return [] }
        if let dict = object as? [String:Any] {
            var result: [[String:Any]] = []
            if let match = dict[key] as? [String:Any] { result.append(match) }
            for k in dict.keys.sorted() where k != key {
                if let value = dict[k] { result.append(contentsOf: radioNodes(value,named:key,depth:depth+1)) }
            }
            return result
        }
        if let array = object as? [Any] { return array.flatMap { radioNodes($0,named:key,depth:depth+1) } }
        return []
    }

    private func radioRuns(_ value: Any?) -> [[String:Any]] {
        (value as? [String:Any])?["runs"] as? [[String:Any]] ?? []
    }
    private func radioText(_ value: Any?) -> String {
        radioRuns(value).compactMap { $0["text"] as? String }.joined()
    }
    private func radioArtists(_ runs: [[String:Any]]) -> String {
        let names = runs.compactMap { run -> String? in
            guard let nav = run["navigationEndpoint"] as? [String:Any],
                  let browse = nav["browseEndpoint"] as? [String:Any],
                  let id = browse["browseId"] as? String,
                  id.hasPrefix("UC"), let name = run["text"] as? String else { return nil }
            return name
        }
        if !names.isEmpty { return names.joined(separator: ", ") }
        let pieces = runs.compactMap { $0["text"] as? String }
        return (pieces.first ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private func radioImage(_ node: [String:Any]) -> String? {
        let thumbs = radioNodes(node["thumbnail"] ?? node, named:"musicThumbnailRenderer").flatMap {
            (($0["thumbnail"] as? [String:Any])?["thumbnails"] as? [[String:Any]]) ?? []
        }
        let direct = (node["thumbnail"] as? [String:Any])?["thumbnails"] as? [[String:Any]] ?? []
        return (thumbs + direct).sorted { ($0["width"] as? Int ?? 0) > ($1["width"] as? Int ?? 0) }
            .compactMap { ($0["url"] as? String).flatMap { trustedArtworkURL($0)?.absoluteString } }.first
    }

    @MainActor private func predictRadio(title: String, artist: String) async -> [PlaylistTrack] {
        guard let search = await radioRequest("search", fields:["query":title + " " + artist, "params":"EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"]) else { return [] }
        var seed: String?
        for node in radioNodes(search,named:"musicResponsiveListItemRenderer") {
            let cols = node["flexColumns"] as? [[String:Any]] ?? []
            guard cols.count >= 2,
                  let first = cols[0]["musicResponsiveListItemFlexColumnRenderer"] as? [String:Any],
                  let second = cols[1]["musicResponsiveListItemFlexColumnRenderer"] as? [String:Any] else { continue }
            let t = radioText(first["text"])
            let a = radioArtists(radioRuns(second["text"]))
            guard clean(t) == clean(title), clean(a) == clean(artist) else { continue }
            let item = node["playlistItemData"] as? [String:Any]
            let nav = radioNodes(first,named:"watchEndpoint").first
            if let id = (item?["videoId"] as? String) ?? (nav?["videoId"] as? String),
               id.count == 11, id.range(of:"^[A-Za-z0-9_-]{11}$",options:.regularExpression) != nil {
                seed = id
                break
            }
        }
        guard let id = seed, !Task.isCancelled,
              let queue = await radioRequest("next", fields:["videoId":id,"playlistId":"RDAMVM"+id,"isAudioOnly":true,"enablePersistentPlaylistPanel":true,"tunerSettingValue":"AUTOMIX_SETTING_NORMAL","watchEndpointMusicSupportedConfigs":["watchEndpointMusicConfig":["musicVideoType":"MUSIC_VIDEO_TYPE_ATV"]]]) else { return [] }
        var result: [PlaylistTrack] = []
        var seen = Set<UInt64>()
        for node in radioNodes(queue,named:"playlistPanelVideoRenderer") {
            guard let candidateID = node["videoId"] as? String, candidateID != id else { continue }
            let t = radioText(node["title"]).trimmingCharacters(in:.whitespacesAndNewlines)
            let a = radioArtists(radioRuns(node["longBylineText"] ?? node["shortBylineText"])).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !t.isEmpty,!a.isEmpty,t.utf8.count <= 200,a.utf8.count <= 200 else { continue }
            let k = trackKey(title:t,artist:a)
            guard k != trackKey(title:title,artist:artist), seen.insert(k).inserted else { continue }
            result.append(PlaylistTrack(title:t,artist:a,artworkURL:radioImage(node)))
            if result.count >= 25 { break }
        }
        return result
    }

    private func trustedArtworkURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased() else { return nil }
        let allowed = ["googleusercontent.com", "ggpht.com", "ytimg.com", "mzstatic.com"]
        return allowed.contains(where: { host == $0 || host.hasSuffix("." + $0) }) ? url : nil
    }

    @MainActor private func downloadPlaylistJPEG(_ url: URL) async -> Data? {
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let final = http.url, trustedArtworkURL(final.absoluteString) != nil,
              data.count <= 5_000_000, let original = UIImage(data: data) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 300, height: 300)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            let factor = max(300 / max(1, original.size.width), 300 / max(1, original.size.height))
            let w = original.size.width * factor, h = original.size.height * factor
            original.draw(in: CGRect(x: (300-w)/2, y: (300-h)/2, width: w, height: h))
        }
        return fitJPEG(image)
    }

    @MainActor private func fetchPrefetchArtwork(_ track: PlaylistTrack) async -> Data? {
        let key = clean(track.title) + "\n" + clean(track.artist)
        if let cached = readCache(key), let image = UIImage(data: cached),
           image.size.width == 300, image.size.height == 300 { return cached }
        if let text = track.artworkURL, let url = trustedArtworkURL(text),
           let jpeg = await downloadPlaylistJPEG(url) {
            if !Task.isCancelled { writeCache(jpeg, key: key); return jpeg }
            return nil
        }
        // The imported YouTube Music cover is preferred. iTunes is a conservative fallback.
        for country in ["US", "VN"] {
            guard !Task.isCancelled else { return nil }
            var components = URLComponents(string: "https://itunes.apple.com/search")!
            components.queryItems = [URLQueryItem(name:"term", value:track.title + " " + track.artist),
                                     URLQueryItem(name:"media",value:"music"), URLQueryItem(name:"entity",value:"song"),
                                     URLQueryItem(name:"country",value:country), URLQueryItem(name:"limit",value:"15")]
            guard let url = components.url else { continue }
            var request = URLRequest(url:url); request.timeoutInterval = 18
            guard let (data, response) = try? await URLSession.shared.data(for:request),
                  !Task.isCancelled, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let results = object["results"] as? [[String:Any]] else { continue }
            guard let result = results.first(where: {
                clean($0["trackName"] as? String ?? "") == clean(track.title) &&
                clean($0["artistName"] as? String ?? "") == clean(track.artist)
            }), let address = result["artworkUrl100"] as? String,
              let imageURL = trustedArtworkURL(address.replacingOccurrences(of:"100x100bb",with:"300x300bb")),
              let jpeg = await downloadPlaylistJPEG(imageURL) else { continue }
            if !Task.isCancelled { writeCache(jpeg,key:key); return jpeg }
            return nil
        }
        return nil
    }


    override init() {
        super.init()
        restorePlaylist()
        central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionRestoreIdentifierKey: "com.s3musicdemo.artwork.central"])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            scan()
        } else {
            status = "Bluetooth unavailable: \(central.state.rawValue)"
            isConnected = false
        }
    }

    func scan() {
        guard central.state == .poweredOn, peripheral == nil else { return }

        // A previously discovered peripheral can be reconnected without scanning.
        // This matters when the screen is locked: background scans are limited.
        if let idString = UserDefaults.standard.string(forKey: "lastESP32ID"),
           let id = UUID(uuidString: idString),
           let saved = central.retrievePeripherals(withIdentifiers: [id]).first {
            peripheral = saved
            saved.delegate = self
            status = "Reconnecting to known ESP32..."
            central.connect(saved, options: nil)
            return
        }

        status = "Scanning for S3 Music..."
        // Unfiltered scanning is needed for first setup while app is visible.
        // iOS requires a UUID filter for scanning in the background.
        let background = UIApplication.shared.applicationState != .active
        central.scanForPeripherals(
            withServices: background ? [BridgeUUID.service] : nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func connectNewDisplay() {
        guard central.state == .poweredOn else { return }
        invalidatePrefetch()
        prefetchSupported = false
        foregroundSettled = false
        prefetchSent.removeAll(); prefetchFailed.removeAll(); prefetchSavedCount = 0
        lookupWork?.cancel()
        networkTask?.cancel()
        lookupID += 1
        let old = peripheral
        peripheral = nil
        artworkCharacteristic = nil
        titleCharacteristic = nil
        artistCharacteristic = nil
        resetTransfer()
        cacheCharacteristic = nil
        ackCharacteristic = nil
        displayCacheKey = 0
        displayCacheHit = false
        connectedArtworkReady = false
        cacheStatus = "Display cache not checked"
        isConnected = false
        title = ""
        artist = ""
        cover = nil
        matchedSong = ""
        lastBLEUpdate = "Waiting for new display"
        UserDefaults.standard.removeObject(forKey: "lastESP32ID")
        central.stopScan()
        if let old = old { central.cancelPeripheralConnection(old) }
        scan()
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let restored = peripherals.first else { return }
        peripheral = restored
        restored.delegate = self
        status = "Restoring ESP32 Bluetooth connection..."
        if restored.state == .connected {
            isConnected = true
            restored.discoverServices([BridgeUUID.service])
        } else {
            central.connect(restored, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard self.peripheral == nil else { return }
        // Do not connect to arbitrary nearby BLE devices.
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name ?? ""
        let advertisedServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        guard name == "S3 Music" || advertisedServices.contains(BridgeUUID.service) else { return }
        self.peripheral = peripheral
        self.peripheral?.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: "lastESP32ID")
        central.stopScan()
        status = "Connecting to ESP32-S3..."
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        status = "Connected. Discovering music bridge..."
        isConnected = true
        peripheral.discoverServices([BridgeUUID.service])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        // Clear stale identifiers so foreground scanning can find the board again.
        UserDefaults.standard.removeObject(forKey: "lastESP32ID")
        invalidatePrefetch()
        prefetchSupported = false; foregroundSettled = false
        prefetchSent.removeAll(); prefetchFailed.removeAll(); prefetchSavedCount = 0
        status = "Connection failed: \(error?.localizedDescription ?? "unknown")"
        self.peripheral = nil
        artworkCharacteristic = nil
        titleCharacteristic = nil
        artistCharacteristic = nil
        isConnected = false
        resetTransfer()
        cacheCharacteristic = nil
        ackCharacteristic = nil
        connectedArtworkReady = false
        scan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        invalidatePrefetch()
        prefetchSupported = false; foregroundSettled = false
        prefetchSent.removeAll(); prefetchFailed.removeAll(); prefetchSavedCount = 0
        status = "Disconnected. Scanning again..."
        self.peripheral = nil
        artworkCharacteristic = nil
        titleCharacteristic = nil
        artistCharacteristic = nil
        isConnected = false
        resetTransfer()
        cacheCharacteristic = nil
        ackCharacteristic = nil
        displayCacheKey = 0
        displayCacheHit = false
        connectedArtworkReady = false
        lookupWork?.cancel()
        networkTask?.cancel()
        lookupID += 1
        if central.state == .poweredOn {
            status = "Reconnecting to ESP32..."
            self.peripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error { status = "Service error: \(error.localizedDescription)"; return }
        guard let service = peripheral.services?.first(where: { $0.uuid == BridgeUUID.service }) else {
            status = "Bridge service not found"
            return
        }
        peripheral.discoverCharacteristics([BridgeUUID.title, BridgeUUID.artist, BridgeUUID.artwork, BridgeUUID.cache, BridgeUUID.ack, BridgeUUID.prefetch], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error { status = "Characteristic error: \(error.localizedDescription)"; return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == BridgeUUID.title {
                titleCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
            }
            if characteristic.uuid == BridgeUUID.artist {
                artistCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
            }
            if characteristic.uuid == BridgeUUID.artwork {
                artworkCharacteristic = characteristic
            }
            if characteristic.uuid == BridgeUUID.cache {
                cacheCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
            }
            if characteristic.uuid == BridgeUUID.prefetch {
                peripheral.readValue(for: characteristic)
            }
            if characteristic.uuid == BridgeUUID.ack {
                ackCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
        connectedArtworkReady = artworkCharacteristic != nil
        status = artworkCharacteristic == nil ? "Artwork characteristic missing" : "Ready — play YouTube Music"
        scheduleLookup()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier, error == nil, let bytes = characteristic.value else { return }
        if characteristic.uuid == BridgeUUID.prefetch {
            prefetchSupported = bytes.count >= 2 && bytes[0] >= 11 && bytes[1] == 1
            schedulePrefetch()
            return
        }
        if characteristic.uuid == BridgeUUID.cache {
            guard bytes.count == 9 else { return }
            displayCacheKey = readLE(bytes, offset: 1, count: 8)
            displayCacheHit = bytes[0] == 1
            cacheStatus = displayCacheHit ? "Display cache HIT" : "Display cache MISS"
            if displayCacheHit && displayCacheKey != 0 && displayCacheKey == trackKey() {
                lookupWork?.cancel()
                networkTask?.cancel()
                lookupID += 1
                pendingJPEG = nil
                status = "Artwork already on display"
                foregroundReady()
            }
            return
        }
        if characteristic.uuid == BridgeUUID.ack {
            guard bytes.count == 11, fastTransfer, !packetQueue.isEmpty,
                  readLE(bytes, offset: 1, count: 8) == activeKey,
                  readLE(bytes, offset: 9, count: 2) == UInt64(transferToken) else { return }
            ackResult = bytes[0] == 1
            if packetIndex >= packetQueue.count { completeFastTransfer() }
            return
        }
        guard let value = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\u{000B}\u{000C}")) else { return }
        if characteristic.uuid == BridgeUUID.title {
            if title != value {
                title = value
                lastBLEUpdate = "Received song: \(value)"
                scheduleLookup()
            }
        } else if characteristic.uuid == BridgeUUID.artist {
            if artist != value {
                artist = value
                lastBLEUpdate = "Received artist: \(value)"
                scheduleLookup()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            lastBLEUpdate = "Notification setup failed: \(error.localizedDescription)"
            return
        }
        if characteristic.uuid == BridgeUUID.ack { if characteristic.isNotifying { scheduleLookup() }; return }
        if characteristic.uuid == BridgeUUID.cache { if characteristic.isNotifying { peripheral.readValue(for: characteristic) }; return }
        if characteristic.isNotifying {
            lastBLEUpdate = "Subscribed to BLE song updates"
            // A song may already be playing when the companion app connects.
            peripheral.readValue(for: characteristic)
        }
    }

    private func scheduleLookup() {
        invalidatePrefetch()
        foregroundSettled = false
        prefetchFailed.removeAll()
        lookupWork?.cancel()
        lookupID += 1
        networkTask?.cancel()
        pendingJPEG = nil
        guard connectedArtworkReady, !title.isEmpty, !artist.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.findCover() }
        lookupWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // Can also be called from the manual Search button for debugging.
    func findCover() {
        invalidatePrefetch()
        foregroundSettled = false
        guard !title.isEmpty, !artist.isEmpty else {
            status = "Enter a title and artist first"
            return
        }
        lookupID += 1
        networkTask?.cancel()
        pendingJPEG = nil
        let id = lookupID
        cover = nil
        matchedSong = ""
        let key = clean(title) + "\n" + clean(artist)
        cacheKey = key
        if displayCacheHit && displayCacheKey != 0 && displayCacheKey == trackKey() {
            if let data = readCache(key) { cover = UIImage(data: data) }
            matchedSong = title + " — " + artist
            status = "Artwork already on display — no Bluetooth transfer"
            foregroundReady()
            return
        }
        if let data = readCache(key), let image = UIImage(data: data) {
            cover = image
            matchedSong = title + " — " + artist
            status = "Cached artwork"
            sendJPEG(data)
            return
        }
        status = "Searching for album artwork..."
        queryArtwork(country: "US", id: id)
    }

    private func queryArtwork(country: String, id: Int) {
        var url = URLComponents(string: "https://itunes.apple.com/search")!
        url.queryItems = [
            URLQueryItem(name: "term", value: "\(title) \(artist)"),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "15"),
            URLQueryItem(name: "country", value: country)
        ]
        guard let endpoint = url.url else { return }
        networkTask = URLSession.shared.dataTask(with: endpoint) { [weak self] data, response, error in
            guard let self = self else { return }
            guard let data = data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [[String: Any]] else {
                DispatchQueue.main.async {
                    if id == self.lookupID { self.status = "Artwork search failed. Check cellular internet."; self.foregroundReady() }
                }
                return
            }
            DispatchQueue.main.async {
                guard id == self.lookupID else { return }
                let normalizedTitle = self.clean(self.title)
                let normalizedArtist = self.clean(self.artist)
                // Reject weak matches rather than showing an unrelated image.
                let best = results.first { result in
                    let t = self.clean(result["trackName"] as? String ?? "")
                    let a = self.clean(result["artistName"] as? String ?? "")
                    return (t == normalizedTitle || t.contains(normalizedTitle) || normalizedTitle.contains(t)) &&
                           (a.contains(normalizedArtist) || normalizedArtist.contains(a)) &&
                           !t.isEmpty && !a.isEmpty
                }
                if let best = best,
                   let address = best["artworkUrl100"] as? String,
                   let imageURL = URL(string: address.replacingOccurrences(of: "100x100bb", with: "300x300bb")) {
                    self.matchedSong = "\(best["trackName"] as? String ?? "") — \(best["artistName"] as? String ?? "")"
                    self.downloadCover(imageURL, id: id)
                } else if country == "US" {
                    self.queryArtwork(country: "VN", id: id)
                } else {
                    self.status = "No confident match found (US/VN catalogs)"
                    self.foregroundReady()
                }
            }
        }
        networkTask?.resume()
    }

    private func clean(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func downloadCover(_ url: URL, id: Int) {
        status = "Downloading matched cover on iPhone..."
        networkTask = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data, let original = UIImage(data: data) else {
                DispatchQueue.main.async { if id == self?.lookupID { self?.status = "Artwork download failed"; self?.foregroundReady() } }
                return
            }
            // Match the JC3248 artwork area, in actual pixels (not Retina points).
            let size = CGSize(width: 300, height: 300)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let small = renderer.image { _ in original.draw(in: CGRect(origin: .zero, size: size)) }
            guard let jpeg = self.fitJPEG(small) else {
                DispatchQueue.main.async { if id == self.lookupID { self.status = "JPEG could not fit the display's 30 KB limit"; self.foregroundReady() } }
                return
            }
            DispatchQueue.main.async {
                guard id == self.lookupID else { return }
                self.cover = small
                self.writeCache(jpeg, key: self.cacheKey)
                self.sendJPEG(jpeg)
            }
        }
        networkTask?.resume()
    }

    private func cacheDirectory() -> URL? {
        guard let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = root.appendingPathComponent("VinylArtwork300_v6", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        return dir
    }
    private func cacheURL(_ key: String) -> URL? {
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory()?.appendingPathComponent(name + ".jpg")
    }
    private func readCache(_ key: String) -> Data? {
        guard let url = cacheURL(key), let data = try? Data(contentsOf: url), data.count <= 30000 else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }
    private func writeCache(_ data: Data, key: String) {
        guard let url = cacheURL(key) else { return }
        try? data.write(to: url, options: .atomic)
        guard let dir = cacheDirectory(), let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        if files.count > 600 {
            let sorted = files.sorted { a,b in
                let ad = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let bd = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ad < bd
            }
            for old in sorted.prefix(files.count - 600) { try? FileManager.default.removeItem(at: old) }
        }
    }

    private func fitJPEG(_ image: UIImage) -> Data? {
        var fallback: Data?
        for quality: CGFloat in [0.82, 0.70, 0.58, 0.46, 0.34, 0.22, 0.12, 0.05] {
            if let data = image.jpegData(compressionQuality: quality), data.count <= 30000 {
                if fallback == nil { fallback = data }
                if data.count <= 22000 { return data }
            }
        }
        return fallback
    }

    func sendTestArtwork() {
        invalidatePrefetch()
        foregroundSettled = false
        lookupWork?.cancel()
        networkTask?.cancel()
        lookupID += 1
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300), format: format).image { context in
            let colors: [UIColor] = [.red, .green, .blue, .yellow]
            for (index, color) in colors.enumerated() {
                color.setFill()
                context.fill(CGRect(x: CGFloat(index % 2) * 150, y: CGFloat(index / 2) * 150, width: 150, height: 150))
            }
            let rect = CGRect(x: 36, y: 110, width: 228, height: 80)
            UIColor.black.setFill()
            context.fill(rect)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            ("BLE TEST" as NSString).draw(in: CGRect(x: 36, y: 130, width: 228, height: 50), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 34), .foregroundColor: UIColor.white, .paragraphStyle: paragraph])
        }
        cover = image
        if let jpeg = fitJPEG(image) { sendJPEG(jpeg, key: 0) }
    }

    // Exact byte-compatible FNV-1a with the ESP32. No locale-dependent normalization.
    private func trackKey() -> UInt64 { trackKey(title: title, artist: artist) }

    private func trackKey(title: String, artist: String) -> UInt64 {
        let trim = CharacterSet(charactersIn: " \t\r\n\u{000B}\u{000C}")
        let t = title.trimmingCharacters(in: trim)
        let a = artist.trimmingCharacters(in: trim)
        guard !t.isEmpty, !a.isEmpty else { return 0 }
        var h: UInt64 = 14695981039346656037
        for b in Array(t.utf8) + [0] + Array(a.utf8) { h = (h ^ UInt64(b)) &* 1099511628211 }
        return h == 0 ? 1 : h
    }

    private func appendLE(_ value: UInt64, count: Int, to data: inout Data) {
        for i in 0..<count { data.append(UInt8(truncatingIfNeeded: value >> (i * 8))) }
    }

    private func readLE(_ data: Data, offset: Int, count: Int) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<count { result |= UInt64(data[offset+i]) << (8*i) }
        return result
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0) }
        }
        return ~crc
    }

    private func resetTransfer() {
        ackTimeout?.cancel()
        packetQueue = []
        packetIndex = 0
        pendingJPEG = nil
        activeJPEG = nil
        ackResult = nil
        fastTransfer = false
        activePrefetch = false
    }

    private func sendJPEG(_ jpeg: Data, key: UInt64? = nil) {
        let k = key ?? trackKey()
        guard peripheral != nil, artworkCharacteristic != nil else {
            status = "Cover found. Connect ESP32 to send it."
            return
        }
        guard jpeg.count >= 4, jpeg.count <= 30000 else {
            status = "JPEG size not supported"
            return
        }
        if k != 0 && displayCacheHit && displayCacheKey == k {
            status = "Artwork already on display"
            foregroundReady()
            return
        }
        if !packetQueue.isEmpty {
            pendingJPEG = jpeg
            pendingKey = k
            return
        }
        retried = false
        beginTransfer(jpeg, key: k, reliable: false)
    }

    private func beginTransfer(_ jpeg: Data, key: UInt64, reliable: Bool, prefetch: Bool = false) {
        guard let p = peripheral, let ch = artworkCharacteristic else { return }
        if prefetch && (!prefetchSupported || ackCharacteristic?.isNotifying != true) { return }
        activePrefetch = prefetch
        activePrefetchEpoch = prefetchEpoch
        activeLookupID = lookupID
        ackTimeout?.cancel()
        activeJPEG = jpeg
        activeKey = key
        artworkBytes = jpeg.count
        transferStart = Date()
        packetQueue = []
        packetIndex = 0
        ackResult = nil
        fastTransfer = ackCharacteristic?.isNotifying == true
        fastNoResponse = fastTransfer && ch.properties.contains(.writeWithoutResponse) && !reliable
        // Acknowledged START/FINISH; flow-controlled unacknowledged data; explicit CRC result.
        var start = Data([fastTransfer ? (prefetch ? 0x14 : 0x11) : 0x01])
        if fastTransfer {
            transferToken &+= 1
            appendLE(key, count: 8, to: &start)
        }
        appendLE(UInt64(jpeg.count), count: 4, to: &start)
        if fastTransfer {
            appendLE(UInt64(crc32(jpeg)), count: 4, to: &start)
            appendLE(UInt64(transferToken), count: 2, to: &start)
        }
        packetQueue.append(start)
        let writeType: CBCharacteristicWriteType = fastNoResponse ? .withoutResponse : .withResponse
        let header = fastTransfer ? 3 : 1
        let chunk = max(1, min(244, p.maximumWriteValueLength(for: writeType)) - header)
        var offset = 0
        while offset < jpeg.count {
            let end = min(offset + chunk, jpeg.count)
            var packet = Data([fastTransfer ? 0x12 : 0x02])
            if fastTransfer { appendLE(UInt64(offset), count: 2, to: &packet) }
            packet.append(jpeg.subdata(in: offset..<end))
            packetQueue.append(packet)
            offset = end
        }
        var finish = Data([fastTransfer ? 0x13 : 0x03])
        if fastTransfer { appendLE(UInt64(transferToken), count: 2, to: &finish) }
        packetQueue.append(finish)
        if prefetch { prefetchStatus = "Saving upcoming cover to display…" }
        else { status = "Sending \(jpeg.count) bytes — \(fastNoResponse ? "fast BLE" : "reliable BLE")" }
        sendNextPacket()
    }

    private func sendNextPacket() {
        guard let p = peripheral, let ch = artworkCharacteristic, !packetQueue.isEmpty else { return }
        if packetIndex >= packetQueue.count {
            if fastTransfer {
                if ackResult != nil { completeFastTransfer(); return }
                let token = transferToken
                let timeout = DispatchWorkItem { [weak self] in
                    guard let self = self, self.transferToken == token, !self.packetQueue.isEmpty else { return }
                    self.ackResult = false
                    self.completeFastTransfer()
                }
                ackTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
            } else {
                finishTransfer("Image transmitted (legacy BLE)")
            }
            return
        }
        if fastNoResponse && packetIndex > 0 && packetIndex < packetQueue.count - 1 {
            while packetIndex < packetQueue.count - 1 && p.canSendWriteWithoutResponse {
                p.writeValue(packetQueue[packetIndex], for: ch, type: .withoutResponse)
                packetIndex += 1
            }
            if packetIndex < packetQueue.count - 1 { return }
        }
        // Finish is sent only after all data has been handed to CoreBluetooth in order.
        p.writeValue(packetQueue[packetIndex], for: ch, type: .withResponse)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard self.peripheral?.identifier == peripheral.identifier, fastNoResponse,
              packetIndex > 0, packetIndex < packetQueue.count - 1 else { return }
        sendNextPacket()
    }

    private func completeFastTransfer() {
        ackTimeout?.cancel()
        if ackResult == true {
            finishTransfer(String(format: "Display verified %d bytes in %.2f s", artworkBytes, Date().timeIntervalSince(transferStart)), verified: true)
        } else if !retried, let jpeg = activeJPEG,
                  (activePrefetch ? (foregroundSettled && pendingJPEG == nil && activePrefetchEpoch == prefetchEpoch && prefetchEnabled) : (activeKey == 0 || activeKey == trackKey())) {
            retried = true
            beginTransfer(jpeg, key: activeKey, reliable: true, prefetch: activePrefetch)
        } else {
            finishTransfer("Artwork rejected or outdated — play another song or retry")
        }
    }

    private func finishTransfer(_ message: String, verified: Bool = false) {
        let wasPrefetch = activePrefetch
        let finishedKey = activeKey
        let finishedEpoch = activePrefetchEpoch
        if wasPrefetch {
            if verified {
                prefetchSent.insert(finishedKey)
                prefetchSavedCount = prefetchSent.count
                prefetchStatus = "Upcoming cover saved to microSD"
            } else if finishedEpoch == prefetchEpoch {
                prefetchFailed.insert(finishedKey)
                prefetchStatus = "Upcoming cover not saved"
            }
        } else {
            status = message
            if finishedKey != 0 && finishedKey == trackKey() && activeLookupID == lookupID {
                foregroundSettled = true
            }
        }
        ackTimeout?.cancel()
        packetQueue = []
        packetIndex = 0
        activeJPEG = nil
        fastTransfer = false
        activePrefetch = false
        if let next = pendingJPEG {
            let key = pendingKey
            pendingJPEG = nil
            if key == 0 || key == trackKey() { sendJPEG(next, key: key) }
        }
        schedulePrefetch()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier,
              characteristic.uuid == BridgeUUID.artwork, !packetQueue.isEmpty else { return }
        if let error = error {
            finishTransfer("BLE send error: \(error.localizedDescription)")
            return
        }
        packetIndex += 1
        sendNextPacket()
    }

}

struct ContentView: View {
    @StateObject private var bridge = ArtworkBridge()
    @State private var importingPlaylist = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("S3 Music Display v11.1")
                    .font(.largeTitle.bold())
                Text(bridge.status)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if let image = bridge.cover {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.gray.opacity(0.16))
                        .frame(width: 220, height: 220)
                        .overlay(Image(systemName: "music.note").font(.system(size: 48)))
                }
                Text(bridge.cacheStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(bridge.lastBLEUpdate)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Song title", text: $bridge.title)
                    .textFieldStyle(.roundedBorder)
                TextField("Artist", text: $bridge.artist)
                    .textFieldStyle(.roundedBorder)
                if !bridge.matchedSong.isEmpty {
                    Text("Matched: \(bridge.matchedSong)")
                        .font(.caption)
                }
                Button("Find & Send Artwork") { bridge.findCover() }
                    .buttonStyle(.borderedProminent)
                    .disabled(bridge.title.isEmpty || bridge.artist.isEmpty)
                Button("Connect New Display") { bridge.connectNewDisplay() }
                    .buttonStyle(.bordered)
                Button("Send Test Artwork") { bridge.sendTestArtwork() }
                    .buttonStyle(.bordered)
                    .disabled(!bridge.isConnected)
                VStack(alignment: .leading, spacing: 12) {
                    Label("Smart artwork preloading", systemImage: "square.stack")
                        .font(.headline)
                    Toggle("Automatic radio prediction", isOn: $bridge.radioMode)
                    if bridge.radioMode { Text("\(bridge.radioCandidates) predicted tracks · no playlist needed").font(.caption) }
                    Text(bridge.playlistName).font(.subheadline)
                    if bridge.playlistCount > 0 {
                        Text("\(bridge.playlistCount) tracks · \(bridge.prefetchSavedCount) saved this session")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Import playlist JSON") { importingPlaylist = true }
                        .buttonStyle(.borderedProminent)
                    Toggle("Auto-preload upcoming artwork", isOn: $bridge.prefetchEnabled)
                    Picker("Look ahead", selection: $bridge.lookAhead) {
                        Text("5").tag(5); Text("10").tag(10); Text("15").tag(15); Text("25").tag(25)
                    }.pickerStyle(.segmented)
                    Text(bridge.prefetchStatus).font(.caption)
                    HStack {
                        Button("Retry window") { bridge.retryPrefetch() }
                        Spacer()
                        Button("Remove playlist", role: .destructive) { bridge.clearPlaylist() }
                    }.font(.caption)
                    Text("Radio predicts related songs using the public catalog, not your actual autoplay queue. Disable radio prediction to use an imported playlist. Keep the app available for BLE and downloads.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(16)
                .background(Color.gray.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                Text("This app looks up matching artwork using your iPhone's internet connection. The ESP32 uses Bluetooth only.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(22)
        }
        .fileImporter(isPresented: $importingPlaylist, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): bridge.importPlaylist(url)
            case .failure(let error): bridge.prefetchStatus = "Import failed: \(error.localizedDescription)"
            }
        }
    }
}
