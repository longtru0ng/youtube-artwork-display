// Paste this entire file into a new Xcode iOS App project's ContentView.swift.
// The project's generated YourProjectNameApp.swift stays unchanged.
// Requires a real iPhone (CoreBluetooth does not run in iOS Simulator).
import SwiftUI
import CoreBluetooth
import UIKit
import CryptoKit
import PhotosUI

private enum BridgeUUID {
    static let service = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001000")
    static let title   = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001001")
    static let artist  = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001002")
    static let artwork = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001003")
    static let cache = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001004")
    static let ack = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001005")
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
    private var pendingPreview: Data?
    private var pendingFallbackKey: UInt64?
    private var fallbackActive = false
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
    private var lookupTask: Task<Void, Never>?
    @Published var performance = "No artwork timings yet"
    private var lookupStarted = Date()
    private var albumHits = 0
    private var previewActive = false
    private var catalogURLs: [String: CatalogMatch] = [:]
    private var cacheKey = ""
    @Published var alternativeArt = false
    @Published var cacheInfo = ""
    private var lastMusicBrainz = Date.distantPast

    func currentTrackIdentity() -> UInt64 { trackKey() }

    func replaceArtwork(_ data: Data, expectedKey: UInt64) {
        guard expectedKey != 0, expectedKey == trackKey(), isConnected,
              ackCharacteristic?.isNotifying == true, packetQueue.isEmpty else {
            status = "Track changed, display disconnected, or transfer busy. Try again."
            return
        }
        guard data.count <= 25_000_000, let original = UIImage(data: data) else { status = "Cannot read selected image"; return }
        lookupWork?.cancel(); networkTask?.cancel(); lookupTask?.cancel(); lookupID += 1
        pendingJPEG = nil
        pendingPreview = nil
        pendingFallbackKey = nil
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let size = CGSize(width: 300, height: 300)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor.black.setFill(); UIRectFill(CGRect(origin: .zero, size: size))
            let factor = max(300 / max(1, original.size.width), 300 / max(1, original.size.height))
            let w = original.size.width * factor, h = original.size.height * factor
            original.draw(in: CGRect(x: (300-w)/2, y: (300-h)/2, width: w, height: h))
        }
        guard let jpeg = fitJPEG(image) else { status = "Selected cover could not fit 30 KB"; return }
        let key = clean(title) + "\n" + clean(artist)
        // Deliberately bypass a stale display cache hit. The existing fast protocol
        // replaces the current track's cached image only if the key still matches.
        cover = image
        writeCache(jpeg, key: key)
        matchedSong = "Manual artwork — " + title
        retried = false
        beginTransfer(jpeg, key: expectedKey, reliable: false)
    }

    func inspectPhoneCache() {
        guard let dir = cacheDirectory(), let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return }
        let jpg = files.filter { $0.pathExtension == "jpg" }
        let bytes = jpg.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        cacheInfo = "\(jpg.count) files · \(bytes / 1024) KiB (iPhone only)"
    }

    func clearPhoneCache() {
        guard packetQueue.isEmpty, let dir = cacheDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "jpg" { try? FileManager.default.removeItem(at: url) }
        inspectPhoneCache()
    }


    override init() {
        super.init()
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
        lookupWork?.cancel()
        networkTask?.cancel(); lookupTask?.cancel()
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
        networkTask?.cancel(); lookupTask?.cancel()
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
        peripheral.discoverCharacteristics([BridgeUUID.title, BridgeUUID.artist, BridgeUUID.artwork, BridgeUUID.cache, BridgeUUID.ack], for: service)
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
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        guard error == nil, let bytes = characteristic.value else { return }
        if characteristic.uuid == BridgeUUID.cache {
            guard bytes.count == 9 else { return }
            displayCacheKey = readLE(bytes, offset: 1, count: 8)
            displayCacheHit = bytes[0] == 1
            cacheStatus = displayCacheHit ? "Display cache HIT" : "Display cache MISS"
            if displayCacheHit && displayCacheKey != 0 && displayCacheKey == trackKey() {
                lookupWork?.cancel()
                networkTask?.cancel(); lookupTask?.cancel()
                lookupID += 1
                pendingJPEG = nil
                pendingPreview = nil
                pendingFallbackKey = nil
                status = "Artwork already on display"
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
        lookupWork?.cancel()
        lookupID += 1
        networkTask?.cancel(); lookupTask?.cancel()
        pendingJPEG = nil
        pendingPreview = nil
        pendingFallbackKey = nil
        guard connectedArtworkReady, !title.isEmpty, !artist.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.findCover() }
        lookupWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // Can also be called from the manual Search button for debugging.
    func findCover() {
        guard !title.isEmpty, !artist.isEmpty else {
            status = "Enter a title and artist first"
            return
        }
        lookupID += 1
        networkTask?.cancel(); lookupTask?.cancel()
        pendingJPEG = nil
        pendingPreview = nil
        pendingFallbackKey = nil
        let id = lookupID
        cover = nil
        matchedSong = ""
        let key = clean(title) + "\n" + clean(artist)
        cacheKey = key
        if displayCacheHit && displayCacheKey != 0 && displayCacheKey == trackKey() {
            if let data = readCache(key) { cover = UIImage(data: data) }
            matchedSong = title + " — " + artist
            status = "Artwork already on display — no Bluetooth transfer"
            return
        }
        if let data = readCache(key), let image = UIImage(data: data) {
            cover = image
            matchedSong = title + " — " + artist
            status = "Cached artwork"
            performance = "iPhone track cache hit"
            sendCover(data, preview: makePreview(image))
            return
        }
        lookupStarted = Date()
        status = "Searching US and Vietnam catalogs..."
        queryArtwork(id: id)
    }

    private struct CatalogMatch: Sendable {
        let title: String
        let artist: String
        let artwork: String
        let albumKey: String?
        let score: Int
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func search(country: String, title: String, artist: String) async -> CatalogMatch? {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: title + " " + artist),
            URLQueryItem(name: "media", value: "music"), URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "15"), URLQueryItem(name: "country", value: country)
        ]
        guard let endpoint = components.url else { return nil }
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else { return nil }
        let nt = normalized(title), na = normalized(artist)
        guard !nt.isEmpty, !na.isEmpty else { return nil }
        var best: CatalogMatch?
        for result in results {
            let rawTitle = result["trackName"] as? String ?? ""
            let rawArtist = result["artistName"] as? String ?? ""
            let t = normalized(rawTitle), a = normalized(rawArtist)
            guard !t.isEmpty, !a.isEmpty, let raw = result["artworkUrl100"] as? String else { continue }
            let address = raw.replacingOccurrences(of: "100x100bb", with: "300x300bb")
            guard let url = URL(string: address), url.scheme == "https",
                  let host = url.host?.lowercased(), host == "mzstatic.com" || host.hasSuffix(".mzstatic.com") else { continue }
            let exact = t == nt && a == na
            let plausible = (t.contains(nt) || nt.contains(t)) && (a.contains(na) || na.contains(a))
            guard exact || plausible else { continue }
            // Only reuse a verified collection/image combination; avoid guessing by album name.
            let albumKey = (result["collectionId"] as? NSNumber).flatMap { id -> String? in
                exact ? "album-v101:\(id.stringValue):\(address)" : nil
            }
            let match = CatalogMatch(title: rawTitle, artist: rawArtist, artwork: address, albumKey: albumKey, score: exact ? 2 : 1)
            if best == nil || match.score > best!.score { best = match }
            if exact { break }
        }
        return best
    }

    private func queryArtwork(id: Int) {
        let t = title, a = artist
        let lookupKey = cacheKey
        if let match = catalogURLs[lookupKey] {
            useCatalogMatch(match, id: id)
            return
        }
        lookupTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            let winner = await withTaskGroup(of: CatalogMatch?.self, returning: CatalogMatch?.self) { group in
                for country in ["US", "VN"] {
                    group.addTask { await Self.search(country: country, title: t, artist: a) }
                }
                var best: CatalogMatch?
                for await candidate in group {
                    guard let match = candidate else { continue }
                    if match.score == 2 { group.cancelAll(); return match }
                    if best == nil || match.score > best!.score { best = match }
                }
                return best
            }
            guard !Task.isCancelled, id == self.lookupID else { return }
            guard let best = winner else {
                if self.alternativeArt { self.queryMusicBrainz(id: id) }
                else { self.requestFallback(id: id, reason: "No matching album artwork") }
                return
            }
            if best.score == 2 {
                if self.catalogURLs.count >= 256 { self.catalogURLs.removeAll(keepingCapacity: true) }
                self.catalogURLs[lookupKey] = best
            }
            self.useCatalogMatch(best, id: id)
        }
    }

    private func useCatalogMatch(_ best: CatalogMatch, id: Int) {
        guard id == lookupID, let url = URL(string: best.artwork) else { return }
            self.matchedSong = best.title + " — " + best.artist
            let lookupMs = Int(Date().timeIntervalSince(self.lookupStarted) * 1000)
            self.performance = "Catalog: \(lookupMs) ms · Album reuse: \(self.albumHits)"
            if let album = best.albumKey, let data = self.readCache(album),
               let image = UIImage(data: data), image.size.width == 300, image.size.height == 300 {
                self.albumHits += 1
                self.performance = "Catalog: \(lookupMs) ms · Album reuse: \(self.albumHits)"
                self.cover = image
                self.status = "Verified album artwork reused"
                self.sendCover(data, preview: self.makePreview(image))
                self.writeCache(data, key: self.cacheKey)
                return
            }
            self.downloadCover(url, id: id, albumKey: best.albumKey)
    }

    private func queryMusicBrainz(id: Int) {
        guard Date().timeIntervalSince(lastMusicBrainz) >= 1 else {
            requestFallback(id: id, reason: "Alternate lookup unavailable")
            return
        }
        lastMusicBrainz = Date()
        let seedTitle = title, seedArtist = artist
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/recording")!
        components.queryItems = [URLQueryItem(name: "query", value: "recording:" + quoted(seedTitle) + " AND artist:" + quoted(seedArtist)), URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "10")]
        guard let url = components.url else { requestFallback(id: id, reason: "Alternate lookup unavailable"); return }
        var request = URLRequest(url: url); request.timeoutInterval = 12
        request.setValue("S3MusicDisplay/10.2 (https://github.com/longtru0ng/youtube-artwork-display)", forHTTPHeaderField: "User-Agent")
        status = "Checking MusicBrainz…"
        networkTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self, id == self.lookupID else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data = data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let recordings = json["recordings"] as? [[String: Any]] else { self.requestFallback(id: id, reason: "Alternate search unavailable"); return }
                for recording in recordings {
                    guard self.clean(recording["title"] as? String ?? "") == self.clean(seedTitle),
                          let credits = recording["artist-credit"] as? [[String: Any]] else { continue }
                    let names = credits.map { ($0["name"] as? String ?? "") + ($0["joinphrase"] as? String ?? "") }.joined()
                    guard self.clean(names) == self.clean(seedArtist),
                          let releases = recording["releases"] as? [[String: Any]] else { continue }
                    // Avoid guessing when the exact recording has multiple different releases.
                    let official = releases.filter { ($0["status"] as? String ?? "").lowercased() == "official" }
                    let unique = Set(official.compactMap { $0["id"] as? String })
                    guard unique.count == 1, let release = unique.first, UUID(uuidString: release) != nil,
                          let imageURL = URL(string: "https://coverartarchive.org/release/" + release + "/front-500") else { continue }
                    self.matchedSong = seedTitle + " — " + seedArtist + " (MusicBrainz)"
                    self.downloadCover(imageURL, id: id)
                    return
                }
                self.requestFallback(id: id, reason: "No matching alternate cover")
            }
        }
        networkTask?.resume()
    }

    private func clean(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func downloadCover(_ url: URL, id: Int, albumKey: String? = nil) {
        let downloadStarted = Date()
        status = "Downloading matched cover on iPhone..."
        networkTask = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data, let original = UIImage(data: data) else {
                DispatchQueue.main.async { self?.requestFallback(id: id, reason: "Artwork download failed") }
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
                DispatchQueue.main.async { self.requestFallback(id: id, reason: "Artwork compression failed") }
                return
            }
            let preview = self.makePreview(small)
            DispatchQueue.main.async {
                guard id == self.lookupID else { return }
                self.cover = small
                self.performance += " · Image: \(Int(Date().timeIntervalSince(downloadStarted)*1000)) ms · \(jpeg.count/1024) KiB"
                self.sendCover(jpeg, preview: preview)
                self.writeCache(jpeg, key: self.cacheKey)
                if let albumKey = albumKey { self.writeCache(jpeg, key: albumKey) }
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
        // Keep 300x300. Choose the highest tested quality within the transfer budget.
        let target = 22000, hardLimit = 30000
        guard let initial = image.jpegData(compressionQuality: 0.82) else { return nil }
        if initial.count <= target { return initial }
        var best: Data?
        var fallback: Data? = initial.count <= hardLimit ? initial : nil
        var lo: CGFloat = 0.05, hi: CGFloat = 0.82
        if let low = image.jpegData(compressionQuality: lo) {
            if low.count <= target { best = low }
            else if low.count <= hardLimit && fallback == nil { fallback = low }
        }
        for _ in 0..<4 {
            let q = (lo + hi) / 2
            guard let data = image.jpegData(compressionQuality: q) else { break }
            if data.count <= target { best = data; lo = q }
            else {
                hi = q
                if data.count <= hardLimit && fallback == nil { fallback = data }
            }
        }
        return best ?? fallback
    }

    func sendTestArtwork() {
        lookupWork?.cancel()
        networkTask?.cancel(); lookupTask?.cancel()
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
    private func trackKey() -> UInt64 {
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
        let table: [UInt32] = [0x00000000,0x1db71064,0x3b6e20c8,0x26d930ac,0x76dc4190,0x6b6b51f4,0x4db26158,0x5005713c,0xedb88320,0xf00f9344,0xd6d6a3e8,0xcb61b38c,0x9b64c2b0,0x86d3d2d4,0xa00ae278,0xbdbdf21c]
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            crc = (crc >> 4) ^ table[Int(crc & 15)]
            crc = (crc >> 4) ^ table[Int(crc & 15)]
        }
        return ~crc
    }

    private func resetTransfer() {
        ackTimeout?.cancel()
        packetQueue = []
        packetIndex = 0
        pendingJPEG = nil
        pendingPreview = nil
        pendingFallbackKey = nil
        activeJPEG = nil
        ackResult = nil
        fastTransfer = false
        previewActive = false
        fallbackActive = false
    }

    // Always generate a small image for a cover that needs a BLE transfer.
    // A full-resolution ESP32 cache hit is still faster than sending a preview.
    private func makePreview(_ source: UIImage) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            source.draw(in: CGRect(origin: .zero, size: size))
        }
        var smallest: Data?
        for q: CGFloat in [0.6, 0.35, 0.15, 0.05, 0.0] {
            if let bytes = image.jpegData(compressionQuality: q), bytes.count <= 30000 {
                if smallest == nil || bytes.count < smallest!.count { smallest = bytes }
                if bytes.count <= 4000 { return bytes }
            }
        }
        return smallest
    }

    // A keyed no-art notification is sent only when a current lookup has ended.
    // The fallback photo is already embedded in firmware; no photo is transmitted.
    private func requestFallback(id: Int, reason: String) {
        guard id == lookupID else { return }
        let key = trackKey()
        guard key != 0, !(displayCacheHit && displayCacheKey == key) else { return }
        performance = reason
        guard peripheral != nil, artworkCharacteristic != nil, ackCharacteristic?.isNotifying == true else {
            status = reason + " — reconnect display to use fallback"
            return
        }
        pendingJPEG = nil
        pendingPreview = nil
        if !packetQueue.isEmpty {
            pendingFallbackKey = key
            return
        }
        sendFallback(key)
    }

    private func sendFallback(_ key: UInt64) {
        guard key != 0, key == trackKey(), packetQueue.isEmpty,
              peripheral != nil, artworkCharacteristic != nil,
              ackCharacteristic?.isNotifying == true,
              !(displayCacheHit && displayCacheKey == key) else { return }
        pendingFallbackKey = nil
        ackTimeout?.cancel()
        activeJPEG = nil
        activeKey = key
        artworkBytes = 0
        transferStart = Date()
        transferToken &+= 1
        var command = Data([0x16])
        appendLE(key, count: 8, to: &command)
        appendLE(UInt64(transferToken), count: 2, to: &command)
        packetQueue = [command]
        packetIndex = 0
        ackResult = nil
        fastTransfer = true
        fastNoResponse = false
        fallbackActive = true
        previewActive = false
        retried = true
        status = "Requesting built-in snowboard artwork"
        sendNextPacket()
    }

    private func sendCover(_ jpeg: Data, preview: Data?) {
        pendingFallbackKey = nil
        let key = trackKey()
        guard let preview = preview, key != 0,
              peripheral != nil, artworkCharacteristic != nil,
              ackCharacteristic?.isNotifying == true,
              !(displayCacheHit && displayCacheKey == key) else {
            sendJPEG(jpeg); return
        }
        if !packetQueue.isEmpty {
            pendingJPEG = jpeg
            pendingPreview = preview
            pendingKey = key
            return
        }
        // Preview is keyed; firmware won't persist artwork smaller than 300x300.
        // Only one image can be in flight. Final cover is queued for the same track.
        pendingJPEG = jpeg
        pendingPreview = nil // This queued image is already the final stage.
        pendingKey = key
        retried = true // never retry a preview; send final cover instead
        previewActive = true
        beginTransfer(preview, key: key, reliable: false)
    }

    private func sendJPEG(_ jpeg: Data, key: UInt64? = nil) {
        pendingFallbackKey = nil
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
            return
        }
        if !packetQueue.isEmpty {
            pendingJPEG = jpeg
            pendingPreview = nil
            pendingFallbackKey = nil
            pendingKey = k
            return
        }
        retried = false
        previewActive = false
        beginTransfer(jpeg, key: k, reliable: false)
    }

    private func beginTransfer(_ jpeg: Data, key: UInt64, reliable: Bool) {
        guard let p = peripheral, let ch = artworkCharacteristic else { return }
        ackTimeout?.cancel()
        fallbackActive = false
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
        var start = Data([fastTransfer ? 0x11 : 0x01])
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
        status = "Sending \(previewActive ? "96 px preview" : "full cover") · \(jpeg.count) bytes — \(fastNoResponse ? "fast BLE" : "reliable BLE")"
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
        if fallbackActive {
            finishTransfer(ackResult == true ? "No artwork available — snowboard photo displayed" : "Fallback not confirmed (track changed or firmware update needed)")
            return
        }
        if ackResult == true {
            let elapsed = Date().timeIntervalSince(transferStart)
            if previewActive {
                performance += String(format: " · 96 px preview: %.0f ms", elapsed * 1000)
            } else {
                performance += String(format: " · 300 px final: %.0f ms", elapsed * 1000)
            }
            finishTransfer(String(format: "Display verified %d bytes in %.2f s", artworkBytes, elapsed))
        } else if !retried, let jpeg = activeJPEG, activeKey == 0 || activeKey == trackKey() {
            retried = true
            beginTransfer(jpeg, key: activeKey, reliable: true)
        } else {
            finishTransfer("Artwork rejected or outdated — play another song or retry")
        }
    }

    private func finishTransfer(_ message: String) {
        status = message
        ackTimeout?.cancel()
        packetQueue = []
        packetIndex = 0
        activeJPEG = nil
        fastTransfer = false
        previewActive = false
        fallbackActive = false
        let fallback = pendingFallbackKey
        pendingFallbackKey = nil
        if let next = pendingJPEG {
            let key = pendingKey
            let preview = pendingPreview
            pendingJPEG = nil
            pendingPreview = nil
            pendingFallbackKey = nil
            if key == 0 || key == trackKey() {
                if let preview = preview { sendCover(next, preview: preview) }
                else { sendJPEG(next, key: key) }
            }
        } else if let fallback = fallback, fallback == trackKey() {
            sendFallback(fallback)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        guard characteristic.uuid == BridgeUUID.artwork, !packetQueue.isEmpty else { return }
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
    @State private var pickedImage: PhotosPickerItem?
    @State private var artworkKey: UInt64 = 0
    @State private var showPhotoPicker = false
    @State private var confirmClear = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("S3 Music Display v10.4.3")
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
                Text(bridge.performance).font(.caption).foregroundStyle(.secondary)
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
                Button {
                    artworkKey = bridge.currentTrackIdentity()
                    pickedImage = nil
                    showPhotoPicker = true
                } label: {
                    Label("Replace current cover", systemImage: "photo")
                }
                .photosPicker(isPresented: $showPhotoPicker, selection: $pickedImage, matching: .images)
                .disabled(!bridge.isConnected || bridge.title.isEmpty || bridge.artist.isEmpty)
                .onChange(of: pickedImage) { item in
                    let key = artworkKey
                    Task {
                        if let item = item, let data = try? await item.loadTransferable(type: Data.self) {
                            await MainActor.run { bridge.replaceArtwork(data, expectedKey: key) }
                        }
                    }
                }
                Text("96 × 96 preview first · 300 × 300 final cover · snowboard photo if no artwork is available").font(.caption).foregroundStyle(.secondary)
                Toggle("Try MusicBrainz if iTunes has no match", isOn: $bridge.alternativeArt)
                DisclosureGroup("iPhone artwork cache") {
                    Text(bridge.cacheInfo).font(.caption)
                    Button("Inspect cache") { bridge.inspectPhoneCache() }
                    Button("Clear iPhone cache", role: .destructive) { confirmClear = true }
                    Text("SD artwork is not deleted.").font(.caption)
                }
                .confirmationDialog("Delete downloaded iPhone artwork?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear iPhone cache", role: .destructive) { bridge.clearPhoneCache() }
                }
                Text("This app looks up matching artwork using your iPhone's internet connection. The ESP32 uses Bluetooth only.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(22)
        }
    }
}
