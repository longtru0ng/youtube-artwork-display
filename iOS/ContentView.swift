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
    static let config = CBUUID(string: "4A8BD2B0-A3B1-4A94-B8AD-49C2F6001007")
}

struct DisplayConfig: Equatable {
    var mode = 0
    var brightness = 70
    var rpm = 1
    var finish = 0
    var palette = 0
    var crossfade = true
    var still = false
    var ambient = true
    var wave = true
    var edge = false
    var adaptive = false
    var sleep = 0
    var bytes: Data {
        var flags = 0
        if crossfade { flags |= 1 }; if still { flags |= 2 }
        if ambient { flags |= 4 }; if wave { flags |= 8 }
        if edge { flags |= 16 }; if adaptive { flags |= 64 }
        return Data([1, UInt8(clamping: mode), UInt8(clamping: brightness), UInt8(clamping: rpm), UInt8(clamping: finish), UInt8(clamping: palette), UInt8(flags), UInt8(clamping: sleep)])
    }
    init() {}
    init?(_ data: Data) {
        let b = Array(data)
        guard b.count == 8, b[0] == 1, b[1] <= 1, (10...100).contains(b[2]), b[3] <= 3, b[4] <= 6, b[5] <= 4, b[6] < 128, b[7] <= 60 else { return nil }
        mode = Int(b[1]); brightness = Int(b[2]); rpm = Int(b[3]); finish = Int(b[4]); palette = Int(b[5]); sleep = Int(b[7])
        crossfade = b[6] & 1 != 0; still = b[6] & 2 != 0; ambient = b[6] & 4 != 0; wave = b[6] & 8 != 0
        edge = b[6] & 16 != 0; adaptive = b[6] & 64 != 0
    }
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
    private var configCharacteristic: CBCharacteristic?
    @Published var displayConfig = DisplayConfig()
    @Published var configAvailable = false
    @Published var configStatus = "Connect a v10.2 display"
    @Published var alternativeArt = false
    @Published var cacheInfo = ""
    private var configTimeout: DispatchWorkItem?
    private var configRequested: DisplayConfig?
    private var lastMusicBrainz = Date.distantPast

    func applyConfig() {
        guard let p = peripheral, let ch = configCharacteristic, configAvailable, isConnected else { return }
        configTimeout?.cancel()
        configRequested = displayConfig
        configStatus = "Applying settings…"
        p.writeValue(displayConfig.bytes, for: ch, type: .withResponse)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.configRequested != nil else { return }
            self.configRequested = nil
            self.configStatus = "No confirmation. Check pairing and try Refresh."
            self.refreshConfig()
        }
        configTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func refreshConfig() {
        guard let p = peripheral, isConnected else {
            configStatus = "Display not connected. Use Connect New Display."
            return
        }
        configStatus = "Reading display settings…"
        if let ch = configCharacteristic {
            p.readValue(for: ch)
        } else if let service = p.services?.first(where: { $0.uuid == BridgeUUID.service }) {
            p.discoverCharacteristics(nil, for: service)
        } else {
            p.discoverServices([BridgeUUID.service])
        }
    }

    private func resetConfig() {
        configTimeout?.cancel()
        configRequested = nil
        configAvailable = false
        configCharacteristic = nil
        configStatus = "Connect a v10.2 display"
    }

    func currentTrackIdentity() -> UInt64 { trackKey() }

    func replaceArtwork(_ data: Data, expectedKey: UInt64) {
        guard expectedKey != 0, expectedKey == trackKey(), isConnected,
              ackCharacteristic?.isNotifying == true, packetQueue.isEmpty else {
            status = "Track changed, display disconnected, or transfer busy. Try again."
            return
        }
        guard data.count <= 25_000_000, let original = UIImage(data: data) else { status = "Cannot read selected image"; return }
        lookupWork?.cancel(); networkTask?.cancel(); lookupID += 1
        pendingJPEG = nil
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
        networkTask?.cancel()
        lookupID += 1
        let old = peripheral
        peripheral = nil
        artworkCharacteristic = nil
        resetConfig()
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
        resetConfig()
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
        resetConfig()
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
        peripheral.discoverCharacteristics(nil, for: service)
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
            if characteristic.uuid == BridgeUUID.config {
                configCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
            }
            if characteristic.uuid == BridgeUUID.ack {
                ackCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
        if configCharacteristic == nil { configStatus = "Settings service missing. Upload v10.2.1, then reconnect." }
        connectedArtworkReady = artworkCharacteristic != nil
        status = artworkCharacteristic == nil ? "Artwork characteristic missing" : "Ready — play YouTube Music"
        scheduleLookup()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if characteristic.uuid == BridgeUUID.config, let error = error {
            configStatus = "Settings read failed: " + error.localizedDescription
            return
        }
        guard error == nil, let bytes = characteristic.value else { return }
        if characteristic.uuid == BridgeUUID.config {
            guard let settings = DisplayConfig(bytes) else {
                configStatus = "Invalid settings packet (" + String(bytes.count) + " bytes)"
                return
            }
            configAvailable = true
            if let wanted = configRequested {
                if settings == wanted {
                    configTimeout?.cancel(); configRequested = nil; configStatus = "Settings confirmed by display"
                } else { return }
            } else { configStatus = "Settings synchronized" }
            displayConfig = settings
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
        if characteristic.uuid == BridgeUUID.config { if characteristic.isNotifying { peripheral.readValue(for: characteristic) }; return }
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
        networkTask?.cancel()
        pendingJPEG = nil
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
                    if id == self.lookupID { self.status = "Artwork search failed. Check cellular internet." }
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
                    if self.alternativeArt { self.queryMusicBrainz(id: id) }
                    else { self.status = "No confident match found (US/VN catalogs)" }
                }
            }
        }
        networkTask?.resume()
    }

    private func queryMusicBrainz(id: Int) {
        guard Date().timeIntervalSince(lastMusicBrainz) >= 1 else {
            status = "Alternate lookup rate limited. Retry shortly."
            return
        }
        lastMusicBrainz = Date()
        let seedTitle = title, seedArtist = artist
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var components = URLComponents(string: "https://musicbrainz.org/ws/2/recording")!
        components.queryItems = [URLQueryItem(name: "query", value: "recording:" + quoted(seedTitle) + " AND artist:" + quoted(seedArtist)), URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "10")]
        guard let url = components.url else { return }
        var request = URLRequest(url: url); request.timeoutInterval = 12
        request.setValue("S3MusicDisplay/10.2 (https://github.com/longtru0ng/youtube-artwork-display)", forHTTPHeaderField: "User-Agent")
        status = "Checking MusicBrainz…"
        networkTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self = self, id == self.lookupID else { return }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data = data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let recordings = json["recordings"] as? [[String: Any]] else { self.status = "Alternate search unavailable"; return }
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
                self.status = "No unambiguous alternate cover found"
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
                DispatchQueue.main.async { if id == self?.lookupID { self?.status = "Artwork download failed" } }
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
                DispatchQueue.main.async { if id == self.lookupID { self.status = "JPEG could not fit the display's 30 KB limit" } }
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

    private func beginTransfer(_ jpeg: Data, key: UInt64, reliable: Bool) {
        guard let p = peripheral, let ch = artworkCharacteristic else { return }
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
        status = "Sending \(jpeg.count) bytes — \(fastNoResponse ? "fast BLE" : "reliable BLE")"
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
            finishTransfer(String(format: "Display verified %d bytes in %.2f s", artworkBytes, Date().timeIntervalSince(transferStart)))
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
        if let next = pendingJPEG {
            let key = pendingKey
            pendingJPEG = nil
            if key == 0 || key == trackKey() { sendJPEG(next, key: key) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard self.peripheral?.identifier == peripheral.identifier else { return }
        if characteristic.uuid == BridgeUUID.config {
            if let error = error { configTimeout?.cancel(); configRequested = nil; configStatus = "Settings failed: \(error.localizedDescription)" }
            return
        }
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
    @State private var showSettings = false
    @State private var confirmClear = false

    private var remoteSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(bridge.configStatus).font(.caption)
            Button("Refresh connection / settings") { bridge.refreshConfig() }.buttonStyle(.bordered)
                .disabled(!bridge.isConnected)
            Group {
            Picker("Mode", selection: $bridge.displayConfig.mode) {
                Text("Vinyl").tag(0); Text("Album").tag(1)
            }.pickerStyle(.segmented)
            Text("Brightness: \(bridge.displayConfig.brightness)%")
            Slider(value: Binding(get: { Double(bridge.displayConfig.brightness) }, set: { bridge.displayConfig.brightness = Int($0) }), in: 10...100, step: 5)
            Picker("RPM", selection: $bridge.displayConfig.rpm) {
                Text("6").tag(0); Text("12").tag(1); Text("20").tag(2); Text("33⅓").tag(3)
            }.pickerStyle(.segmented)
            Picker("Finish", selection: $bridge.displayConfig.finish) {
                ForEach(Array(["Classic black", "Champagne", "Silver", "Smoked", "Album color", "Ice blue", "Marbled silver"].enumerated()), id: \.offset) { item in Text(item.element).tag(item.offset) }
            }
            Picker("Palette", selection: $bridge.displayConfig.palette) {
                ForEach(Array(["Automatic", "Champagne", "Silver", "Navy", "Rose"].enumerated()), id: \.offset) { item in Text(item.element).tag(item.offset) }
            }
            Toggle("Crossfade", isOn: $bridge.displayConfig.crossfade)
            Toggle("Still display", isOn: $bridge.displayConfig.still)
            Toggle("Vinyl ambient lighting", isOn: $bridge.displayConfig.ambient)
            Toggle("Wavy progress", isOn: $bridge.displayConfig.wave)
            Toggle("Edge lighting", isOn: $bridge.displayConfig.edge)
            Toggle("Adaptive frame interval", isOn: $bridge.displayConfig.adaptive)
            Stepper("Sleep after pause: " + (bridge.displayConfig.sleep == 0 ? "Off" : "\(bridge.displayConfig.sleep) min"), value: $bridge.displayConfig.sleep, in: 0...60, step: 5)
            HStack {
                Button("Refresh") { bridge.refreshConfig() }.buttonStyle(.bordered)
                Button("Apply settings") { bridge.applyConfig() }.buttonStyle(.borderedProminent)
            }
            }.disabled(!bridge.configAvailable)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("S3 Music Display v10.2.1")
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
                Toggle("Try MusicBrainz if iTunes has no match", isOn: $bridge.alternativeArt)
                DisclosureGroup("Remote display settings", isExpanded: $showSettings) { remoteSettings }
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
