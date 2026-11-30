// Companion tests for the offline local-hydration path:
//   - `Acervo.withOfflineMode` (Acervo.swift)
//   - offline branch of `Acervo.hydrateComponent` (Acervo+Hydration.swift)
//   - offline refusal in `Acervo.ensureComponentReady` (Acervo+ComponentDownloads.swift)
//   - `Acervo.isComponentReady(_:in:)` / `Acervo.isModelAvailable(_:in:)`
import CryptoKit
import Foundation
import Testing

@testable import SwiftAcervo

extension SharedStaticStateSuite.MockURLProtocolSuite {

  /// Proves that, under task-scoped offline mode, SwiftAcervo loads a model
  /// whose files are on disk from its local manifest and makes zero network
  /// requests, and refuses (typed error, zero requests) when they aren't.
  ///
  /// Every test hands SwiftAcervo a `MockURLProtocol` session whose responder
  /// serves a valid manifest, so a stray fetch would *succeed* — the request
  /// counter, not an error, is what proves no fetch happened.
  @Suite("Offline Local Hydration")
  struct OfflineLocalHydrationTests {

    // MARK: - Fixtures

    private struct Fixture {
      let root: URL
      let modelId: String
      let componentId: String
      let manifest: CDNManifest
      let files: [String: Data]

      var modelDir: URL { root.appendingPathComponent(Acervo.slugify(modelId)) }
    }

    /// Builds a temp models root, a bare (un-hydrated) registration, and a
    /// three-file manifest whose sizes and hashes match `files`. Nothing is
    /// written to disk yet.
    private static func makeFixture() throws -> Fixture {
      let uid = UUID().uuidString.prefix(8)
      let modelId = "offline-hydrate/repo-\(uid)"
      let componentId = "offline-hydrate-comp-\(uid)"
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("OfflineLocalHydrationTests-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

      let files: [String: Data] = [
        "config.json": Data(#"{"model_type":"test"}"#.utf8),
        "tokenizer.json": Data(repeating: 0x41, count: 512),
        "speech_tokenizer/model.safetensors": Data(repeating: 0x42, count: 2048),
      ]
      let entries = files.keys.sorted().map { path in
        CDNManifestFile(
          path: path,
          sha256: SHA256.hash(data: files[path]!).map { String(format: "%02x", $0) }.joined(),
          sizeBytes: Int64(files[path]!.count)
        )
      }
      let manifest = CDNManifest(
        manifestVersion: CDNManifest.supportedVersion,
        modelId: modelId,
        slug: Acervo.slugify(modelId),
        updatedAt: "2026-11-29T00:00:00Z",
        files: entries,
        manifestChecksum: CDNManifest.computeChecksum(from: entries.map(\.sha256))
      )

      Acervo.register(
        ComponentDescriptor(
          id: componentId,
          type: .backbone,
          displayName: "Offline Hydration Test",
          repoId: modelId,
          minimumMemoryBytes: 0
        ))

      return Fixture(
        root: root, modelId: modelId, componentId: componentId,
        manifest: manifest, files: files)
    }

    private static func writeFiles(_ f: Fixture, skipping skipped: Set<String> = []) throws {
      for (path, data) in f.files where !skipped.contains(path) {
        let url = f.modelDir.appendingPathComponent(path)
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
      }
    }

    /// Writes the EM-1 `manifest.json` the downloader leaves next to the files.
    private static func writeManifest(_ f: Fixture, _ manifest: CDNManifest? = nil) throws {
      try FileManager.default.createDirectory(at: f.modelDir, withIntermediateDirectories: true)
      let data = try JSONEncoder().encode(manifest ?? f.manifest)
      try data.write(to: f.modelDir.appendingPathComponent(AcervoDownloader.manifestFilename))
    }

    /// Serves the fixture's manifest for any request, so a fetch would succeed.
    private static func serveManifest(_ f: Fixture) throws {
      let encoded = try JSONEncoder().encode(f.manifest)
      MockURLProtocol.responder = { request in
        (
          HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!,
          encoded
        )
      }
    }

    private static func cleanup(_ f: Fixture) {
      Acervo.unregister(f.componentId)
      try? FileManager.default.removeItem(at: f.root)
    }

    private static func expectOfflineError(
      _ body: () async throws -> Void,
      sourceLocation: SourceLocation = #_sourceLocation
    ) async {
      do {
        try await body()
        Issue.record("expected AcervoError.offlineModeActive", sourceLocation: sourceLocation)
      } catch AcervoError.offlineModeActive {
        // expected
      } catch {
        Issue.record(
          "expected offlineModeActive, got \(error)", sourceLocation: sourceLocation)
      }
    }

    // MARK: - Scope

    @Test("withOfflineMode scopes the gate to the task tree")
    func scopeIsTaskLocal() async throws {
      // The env var is serialized by the grandparent suite; skip if a
      // developer runs the suite with ACERVO_OFFLINE=1 exported.
      try #require(
        ProcessInfo.processInfo.environment[Acervo.offlineModeEnvironmentVariable] != "1")
      #expect(Acervo.isOfflineModeActive == false)
      await Acervo.withOfflineMode {
        #expect(Acervo.isOfflineModeActive == true)
        // Child and unstructured tasks inherit it, so a SwiftAcervo call
        // made inside another package's code is covered too.
        let child = await Task { Acervo.isOfflineModeActive }.value
        #expect(child == true)
        async let grandchild = Acervo.isOfflineModeActive
        #expect(await grandchild == true)
      }
      #expect(Acervo.isOfflineModeActive == false)
    }

    // MARK: - Present files: ready with no request

    @Test("Offline ensureComponentReady hydrates from manifest.json and makes no request")
    func presentFilesReadyWithoutNetwork() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      try Self.writeManifest(f)
      try Self.serveManifest(f)

      #expect(Acervo.component(f.componentId)?.isHydrated == false)

      try await Acervo.withOfflineMode {
        try await Acervo.ensureComponentReady(
          f.componentId, in: f.root, session: MockURLProtocol.session())
      }

      #expect(MockURLProtocol.requestCount == 0)
      let hydrated = try #require(Acervo.component(f.componentId))
      #expect(hydrated.isHydrated)
      #expect(Set(hydrated.files.map(\.relativePath)) == Set(f.files.keys))
      #expect(Acervo.isComponentReady(f.componentId, in: f.root))
    }

    @Test("Offline hydration falls back to the legacy .acervo-manifest.json")
    func legacyManifestCacheIsUsed() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      try AcervoDownloader.persistManifest(f.manifest, in: f.root)
      try Self.serveManifest(f)

      try await Acervo.withOfflineMode {
        try await Acervo.ensureComponentReady(
          f.componentId, in: f.root, session: MockURLProtocol.session())
      }

      #expect(MockURLProtocol.requestCount == 0)
      #expect(Acervo.component(f.componentId)?.isHydrated == true)
    }

    @Test("ACERVO_OFFLINE=1 also hydrates from the local manifest")
    func environmentGateUsesLocalManifest() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      try Self.writeManifest(f)
      try Self.serveManifest(f)

      let key = Acervo.offlineModeEnvironmentVariable
      let prior = ProcessInfo.processInfo.environment[key]
      setenv(key, "1", 1)
      defer {
        if let prior { setenv(key, prior, 1) } else { unsetenv(key) }
      }

      try await Acervo.ensureComponentReady(
        f.componentId, in: f.root, session: MockURLProtocol.session())
      #expect(MockURLProtocol.requestCount == 0)
      #expect(Acervo.component(f.componentId)?.isHydrated == true)
    }

    // MARK: - Missing files / manifest: typed error, no request

    @Test("Offline ensureComponentReady throws offlineModeActive when a file is missing")
    func missingFileThrowsWithoutNetwork() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f, skipping: ["speech_tokenizer/model.safetensors"])
      try Self.writeManifest(f)
      try Self.serveManifest(f)

      await Self.expectOfflineError {
        try await Acervo.withOfflineMode {
          try await Acervo.ensureComponentReady(
            f.componentId, in: f.root, session: MockURLProtocol.session())
        }
      }
      #expect(MockURLProtocol.requestCount == 0)
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))
    }

    @Test("Offline ensureComponentReady throws offlineModeActive with no local manifest")
    func missingManifestThrowsWithoutNetwork() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)  // files present, but nothing says what "complete" is
      try Self.serveManifest(f)

      await Self.expectOfflineError {
        try await Acervo.withOfflineMode {
          try await Acervo.ensureComponentReady(
            f.componentId, in: f.root, session: MockURLProtocol.session())
        }
      }
      #expect(MockURLProtocol.requestCount == 0)
      #expect(Acervo.component(f.componentId)?.isHydrated == false)
    }

    @Test("Offline hydration rejects a local manifest that fails its checksum")
    func corruptManifestIsRejected() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      let tampered = CDNManifest(
        manifestVersion: f.manifest.manifestVersion,
        modelId: f.manifest.modelId,
        slug: f.manifest.slug,
        updatedAt: f.manifest.updatedAt,
        files: f.manifest.files,
        manifestChecksum: String(repeating: "0", count: 64)
      )
      try Self.writeManifest(f, tampered)
      try Self.serveManifest(f)

      await Self.expectOfflineError {
        try await Acervo.withOfflineMode {
          try await Acervo.ensureComponentReady(
            f.componentId, in: f.root, session: MockURLProtocol.session())
        }
      }
      #expect(MockURLProtocol.requestCount == 0)
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))
    }

    @Test("Offline downloadComponent throws offlineModeActive with no request")
    func downloadComponentRefusesOffline() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeManifest(f)  // manifest but no files
      try Self.serveManifest(f)

      await Self.expectOfflineError {
        try await Acervo.withOfflineMode {
          try await Acervo.downloadComponent(
            f.componentId, in: f.root, session: MockURLProtocol.session())
        }
      }
      #expect(MockURLProtocol.requestCount == 0)
    }

    // MARK: - Control: the counter does see an online fetch

    @Test("Outside withOfflineMode the same hydration does fetch (counter control)")
    func onlineHydrationFetches() async throws {
      try #require(
        ProcessInfo.processInfo.environment[Acervo.offlineModeEnvironmentVariable] != "1")
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      try Self.writeManifest(f)
      try Self.serveManifest(f)

      try await Acervo.ensureComponentReady(
        f.componentId, in: f.root, session: MockURLProtocol.session())
      #expect(MockURLProtocol.requestCount == 1)
    }

    // MARK: - On-disk checks

    @Test("isComponentReady(_:in:) and isModelAvailable(_:in:) track the files on disk")
    func onDiskChecks() throws {
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }

      // Nothing on disk.
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))
      #expect(!Acervo.isModelAvailable(f.modelId, in: f.root))

      // Files but no manifest: completeness can't be confirmed.
      try Self.writeFiles(f, skipping: ["tokenizer.json"])
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))

      // Manifest, one file missing.
      try Self.writeManifest(f)
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))
      #expect(!Acervo.isModelAvailable(f.modelId, in: f.root))

      // Everything present. The descriptor stays un-hydrated: the check
      // reads the local manifest without touching the registry.
      try Self.writeFiles(f)
      #expect(Acervo.isComponentReady(f.componentId, in: f.root))
      #expect(Acervo.isModelAvailable(f.modelId, in: f.root))
      #expect(Acervo.component(f.componentId)?.isHydrated == false)

      // A wrong-size file flips it back.
      try Data("x".utf8).write(to: f.modelDir.appendingPathComponent("config.json"))
      #expect(!Acervo.isComponentReady(f.componentId, in: f.root))
      #expect(!Acervo.isModelAvailable(f.modelId, in: f.root))

      // Unregistered component.
      #expect(!Acervo.isComponentReady("offline-hydrate-not-registered", in: f.root))
    }

    @Test("On-disk checks don't trap when no models directory is configured")
    func onDiskChecksDoNotTrapWithoutAppGroup() throws {
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }
      try Self.writeFiles(f)
      try Self.writeManifest(f)

      let keys = [Acervo.modelsDirectoryOverrideVariable, Acervo.appGroupEnvironmentVariable]
      let priors = keys.map { ProcessInfo.processInfo.environment[$0] }
      keys.forEach { unsetenv($0) }
      defer {
        for (key, prior) in zip(keys, priors) {
          if let prior { setenv(key, prior, 1) } else { unsetenv(key) }
        }
      }
      // A host signed with an App Group entitlement still resolves one;
      // the unconfigured state is unreachable there.
      guard Acervo.resolvedAppGroupIdentifier == nil else { return }
      #expect(Acervo.resolvedSharedModelsDirectory == nil)

      // `sharedModelsDirectory` would call fatalError here; these must not.
      #expect(Acervo.isComponentReady(f.componentId, in: f.root))
      #expect(Acervo.isModelAvailable(f.modelId, in: f.root))
    }

    @Test("Public hydrateComponent offline with no models directory throws, no trap")
    func publicHydrateOfflineWithoutModelsDirectory() async throws {
      MockURLProtocol.reset()
      defer { MockURLProtocol.reset() }
      let f = try Self.makeFixture()
      defer { Self.cleanup(f) }

      let keys = [Acervo.modelsDirectoryOverrideVariable, Acervo.appGroupEnvironmentVariable]
      let priors = keys.map { ProcessInfo.processInfo.environment[$0] }
      keys.forEach { unsetenv($0) }
      defer {
        for (key, prior) in zip(keys, priors) {
          if let prior { setenv(key, prior, 1) } else { unsetenv(key) }
        }
      }
      guard Acervo.resolvedAppGroupIdentifier == nil else { return }

      await Self.expectOfflineError {
        try await Acervo.withOfflineMode {
          try await Acervo.hydrateComponent(f.componentId)
        }
      }
      #expect(Acervo.component(f.componentId)?.isHydrated == false)
    }
  }
}
