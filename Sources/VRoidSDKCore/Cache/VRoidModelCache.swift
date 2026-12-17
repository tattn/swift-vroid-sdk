#if canImport(FoundationEssentials)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Persistent cache of downloaded model files, keyed by model version and
/// kept while their download licenses allow.
///
/// The caller seals (encrypts) the files and reads and writes them itself:
/// the cache only decides where they live and how long they are kept, so that
/// each platform can keep the key in its own secure storage and stream a
/// model without holding it in memory. Plaintext model data must never be
/// persisted. When a sealed file fails to open,
/// ``remove(modelID:versionID:)`` it and download again.
///
/// Not thread-safe; serialize access to one instance.
///
/// Layout:
/// ```
/// <directory>/
/// ├── metadata.json
/// ├── Models/<modelID>_<versionID>.bin   (sealed by the caller)
/// └── tmp/                               (scratch, purged on first use)
/// ```
public final class VRoidModelCache {
    private struct Entry: Codable {
        let characterModelID: String
        let characterModelVersionID: String
        var downloadLicenseID: String
        var downloadLicenseExpiresAt: Date
        var lastAccessedAt: Date
        /// Size of the sealed file, for byte-based eviction.
        var sizeBytes: Int
    }

    private struct Metadata: Codable {
        var formatVersion: Int
        var entries: [String: Entry]
    }

    private static let currentFormatVersion = 2

    private let directory: URL
    private let configuration: VRoidCacheConfiguration
    private let dateProvider: any DateProviding

    private var metadata: Metadata?
    private var didPurgeLeftovers = false

    public convenience init(directory: URL, configuration: VRoidCacheConfiguration = VRoidCacheConfiguration()) {
        self.init(directory: directory, configuration: configuration, dateProvider: SystemDateProvider())
    }

    package init(directory: URL, configuration: VRoidCacheConfiguration, dateProvider: any DateProviding) {
        self.directory = directory
        self.configuration = configuration
        self.dateProvider = dateProvider
    }

    // MARK: Lookup

    /// The download license of the given model version if it is cached and the
    /// license has not expired. Use the cached file instead of downloading
    /// again in that case.
    public func validLicense(modelID: String, versionID: String) -> VRoidDownloadLicense? {
        purgeLeftoversIfNeeded()
        let key = Self.key(modelID: modelID, versionID: versionID)
        guard let entry = loadMetadata().entries[key] else { return nil }
        guard entry.downloadLicenseExpiresAt > dateProvider.now else {
            // Keep the sealed file: a freshly issued license revalidates it
            // via updateLicenseIfPresent(_:) without re-downloading.
            return nil
        }
        guard FileManager.default.fileExists(atPath: modelFileURL(forKey: key).path) else {
            remove(modelID: modelID, versionID: versionID)
            return nil
        }
        return VRoidDownloadLicense(
            id: entry.downloadLicenseID,
            characterModelID: modelID,
            characterModelVersionID: versionID,
            expiresAt: entry.downloadLicenseExpiresAt
        )
    }

    /// The location of the sealed model file, marking it as recently used.
    public func sealedFileURL(modelID: String, versionID: String) -> URL? {
        purgeLeftoversIfNeeded()
        let key = Self.key(modelID: modelID, versionID: versionID)
        guard loadMetadata().entries[key] != nil else { return nil }
        let url = modelFileURL(forKey: key)
        guard FileManager.default.fileExists(atPath: url.path) else {
            remove(modelID: modelID, versionID: versionID)
            return nil
        }
        // Updated in memory only and persisted opportunistically (on store
        // and removal); losing a touch merely degrades LRU ordering, which
        // is not worth a file write per cache read.
        modifyMetadata { $0.entries[key]?.lastAccessedAt = dateProvider.now }
        return url
    }

    // MARK: Storage

    /// A new location to write a sealed model file to before passing it to
    /// ``store(sealedFileAt:license:)``. Remove it with
    /// ``removeTemporaryFile(at:)`` if it is not stored; files left behind
    /// (e.g. after a crash) are purged on the cache's first use.
    public func makeTemporarySealedFileURL() throws -> URL {
        try makeTemporaryFileURL(pathExtension: "bin")
    }

    /// Moves the sealed model file at `url` that `license` authorizes into
    /// the cache. Other versions of the same model are removed: a newly
    /// issued license always names the latest version.
    public func store(sealedFileAt url: URL, license: VRoidDownloadLicense) throws {
        purgeLeftoversIfNeeded()
        // Load metadata first: the initial load may wipe the models directory
        // when the metadata file is missing or incompatible.
        _ = loadMetadata()

        let key = Self.key(modelID: license.characterModelID, versionID: license.characterModelVersionID)
        let destination = modelFileURL(forKey: key)
        let sizeBytes = Self.fileSize(at: url)
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            throw VRoidHubError.cacheFailed
        }

        let outdatedKeys = modifyMetadata { metadata in
            let outdated = metadata.entries
                .filter { $0.key != key && $0.value.characterModelID == license.characterModelID }
                .map(\.key)
            for outdatedKey in outdated {
                metadata.entries.removeValue(forKey: outdatedKey)
            }
            metadata.entries[key] = Entry(
                characterModelID: license.characterModelID,
                characterModelVersionID: license.characterModelVersionID,
                downloadLicenseID: license.id,
                downloadLicenseExpiresAt: license.expiresAt,
                lastAccessedAt: dateProvider.now,
                sizeBytes: sizeBytes
            )
            return outdated
        }
        for removedKey in outdatedKeys + evictIfNeeded() {
            try? FileManager.default.removeItem(at: modelFileURL(forKey: removedKey))
        }
        saveMetadata()
    }

    /// Replaces the license metadata when the exact model version is already
    /// cached. The newly issued license authorizes reusing the sealed bytes.
    public func updateLicenseIfPresent(_ license: VRoidDownloadLicense) -> Bool {
        purgeLeftoversIfNeeded()
        let key = Self.key(
            modelID: license.characterModelID,
            versionID: license.characterModelVersionID
        )
        guard loadMetadata().entries[key] != nil,
              FileManager.default.fileExists(atPath: modelFileURL(forKey: key).path)
        else {
            return false
        }
        modifyMetadata { metadata in
            metadata.entries[key]?.downloadLicenseID = license.id
            metadata.entries[key]?.downloadLicenseExpiresAt = license.expiresAt
            metadata.entries[key]?.lastAccessedAt = dateProvider.now
        }
        saveMetadata()
        return true
    }

    /// Removes a cached model version, e.g. one whose sealed bytes no longer open.
    public func remove(modelID: String, versionID: String) {
        let key = Self.key(modelID: modelID, versionID: versionID)
        modifyMetadata { $0.entries.removeValue(forKey: key) }
        try? FileManager.default.removeItem(at: modelFileURL(forKey: key))
        saveMetadata()
    }

    /// Removes every cached model and temporary file. Call it when the
    /// session ends (sign-out, or the user revoked the app on VRoid Hub):
    /// models downloaded under a session must not stay usable after it.
    public func removeAll() {
        metadata = Metadata(formatVersion: Self.currentFormatVersion, entries: [:])
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Temporary files

    /// A new location to write plaintext model data to for a reader that
    /// needs a file. Remove it with ``removeTemporaryFile(at:)`` as soon as it
    /// has been read; files left behind (e.g. after a crash) are purged on the
    /// cache's first use.
    public func makeTemporaryPlaintextFileURL() throws -> URL {
        try makeTemporaryFileURL(pathExtension: "vrm")
    }

    public func removeTemporaryFile(at url: URL) {
        // Only delete files the cache itself created.
        guard url.deletingLastPathComponent() == temporaryDirectory else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Internals

    private func makeTemporaryFileURL(pathExtension: String) throws -> URL {
        purgeLeftoversIfNeeded()
        do {
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            throw VRoidHubError.cacheFailed
        }
        return temporaryDirectory.appending(path: "\(UUID().uuidString).\(pathExtension)")
    }

    private static func fileSize(at url: URL) -> Int {
        // An NSNumber on Darwin, a UInt with FoundationEssentials elsewhere.
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
        return (size as? UInt).map { Int($0) } ?? (size as? Int) ?? 0
    }

    private static func key(modelID: String, versionID: String) -> String {
        "\(modelID)_\(versionID)"
    }

    /// One-time cleanup of leftover plaintext files from previous runs,
    /// deferred to the first cache operation so that creating the cache does
    /// not pay disk I/O.
    private func purgeLeftoversIfNeeded() {
        guard !didPurgeLeftovers else { return }
        didPurgeLeftovers = true
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private var modelsDirectory: URL {
        directory.appending(path: "Models", directoryHint: .isDirectory)
    }

    private var temporaryDirectory: URL {
        directory.appending(path: "tmp", directoryHint: .isDirectory)
    }

    private var metadataURL: URL {
        directory.appending(path: "metadata.json")
    }

    private func modelFileURL(forKey key: String) -> URL {
        modelsDirectory.appending(path: "\(key).bin")
    }

    private func loadMetadata() -> Metadata {
        if let metadata { return metadata }
        let loaded: Metadata
        if let data = try? Data(contentsOf: metadataURL),
           let decoded = try? JSONDecoder().decode(Metadata.self, from: data),
           decoded.formatVersion == Self.currentFormatVersion {
            loaded = decoded
        } else {
            // Missing, corrupted, or incompatible metadata: start fresh.
            loaded = Metadata(formatVersion: Self.currentFormatVersion, entries: [:])
            try? FileManager.default.removeItem(at: modelsDirectory)
        }
        metadata = loaded
        return loaded
    }

    private func saveMetadata() {
        guard let metadata else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(metadata)
            try data.write(to: metadataURL, options: .atomic)
        } catch {
            // A failed metadata write degrades to a cache miss on next launch.
        }
    }

    /// Single mutation path for the metadata; guarantees it is loaded first.
    @discardableResult
    private func modifyMetadata<T>(_ mutate: (inout Metadata) -> T) -> T {
        var loaded = loadMetadata()
        let result = mutate(&loaded)
        metadata = loaded
        return result
    }

    /// Drops least recently used entries beyond the limits and returns their keys.
    private func evictIfNeeded() -> [String] {
        modifyMetadata { metadata -> [String] in
            var totalBytes = metadata.entries.values.reduce(0) { $0 + $1.sizeBytes }
            func overLimit() -> Bool {
                if metadata.entries.count > configuration.maximumModelCount { return true }
                if let maximumTotalBytes = configuration.maximumTotalBytes {
                    return totalBytes > maximumTotalBytes
                }
                return false
            }
            guard overLimit() else { return [] }

            var removed: [String] = []
            let leastRecentlyUsedFirst = metadata.entries
                .sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
            // Never evict down to zero: the most recently stored model must
            // survive so that it stays readable right after downloading.
            for (key, entry) in leastRecentlyUsedFirst where overLimit() && metadata.entries.count > 1 {
                metadata.entries.removeValue(forKey: key)
                totalBytes -= entry.sizeBytes
                removed.append(key)
            }
            return removed
        }
    }
}
