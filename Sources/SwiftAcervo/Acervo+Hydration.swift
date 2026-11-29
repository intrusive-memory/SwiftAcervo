// Acervo+Hydration.swift
// SwiftAcervo
//
// Manifest-driven component hydration: fetches the CDN manifest for a
// registered component and rebuilds its descriptor with a populated file list.
//
// Contains the public `Acervo.hydrateComponent` API and the companion
// `HydrationCoalescer` actor — following the ValidityOracle.swift template
// of concern + single-use helper type in one file.

import Foundation

/// Coalesces concurrent hydration requests for the same component ID into a
/// single in-flight `Task`. All subsequent callers await the same work until
/// it completes; the slot is cleared on completion so a later call re-fetches.
internal actor HydrationCoalescer {
  private var inflight: [String: Task<Void, Error>] = [:]

  func hydrate(
    _ id: String,
    fetch: @Sendable @escaping () async throws -> Void
  ) async throws {
    if let existing = inflight[id] {
      try await existing.value
      return
    }
    let task = Task { try await fetch() }
    inflight[id] = task
    defer { inflight[id] = nil }
    try await task.value
  }
}

extension Acervo {

  /// Shared coalescer; single-flight key is componentId.
  private static let hydrationCoalescer = HydrationCoalescer()

  /// Fetches the CDN manifest for a registered component and rebuilds its
  /// descriptor with a populated file list.
  ///
  /// Concurrent calls for the same `componentId` coalesce into a single
  /// network fetch. A later call (after completion) re-fetches so that
  /// CDN manifest updates between app launches are picked up.
  ///
  /// Under offline mode (``isOfflineModeActive``: `ACERVO_OFFLINE=1` or
  /// inside ``withOfflineMode(isolation:_:)``) no fetch is made. The
  /// descriptor is rebuilt from the manifest stored in the model's
  /// directory under ``resolvedSharedModelsDirectory`` instead, validated
  /// like a CDN manifest (version, model id, checksum).
  ///
  /// - Parameter componentId: The ID of a component registered with Acervo.
  /// - Throws: `AcervoError.componentNotRegistered` if `componentId` is
  ///   unknown; any manifest-related error from `fetchManifest`;
  ///   `AcervoError.offlineModeActive` under offline mode when no valid
  ///   local manifest exists (or the models directory can't be resolved).
  public static func hydrateComponent(
    _ componentId: String,
    telemetry: (any AcervoTelemetryReporter)? = nil
  ) async throws {
    try await hydrateComponent(
      componentId,
      session: SecureDownloadSession.shared,
      telemetry: telemetry
    )
  }

  /// Internal overload that accepts an injected `URLSession` so tests can
  /// stub the CDN via `MockURLProtocol`, and the models directory that an
  /// offline hydration reads its local manifest from (`nil` resolves
  /// ``resolvedSharedModelsDirectory``, which never traps).
  static func hydrateComponent(
    _ componentId: String,
    session: URLSession,
    in baseDirectory: URL? = nil,
    telemetry: (any AcervoTelemetryReporter)? = nil
  ) async throws {
    // Snapshot the gate here, in the caller's task, and pass it down
    // explicitly: the coalescer runs the work in a new Task, and offline
    // and online callers must never share one in-flight hydration (an
    // offline caller must not wait on, or be satisfied by, a network fetch).
    if isOfflineModeActive {
      let directory = baseDirectory ?? resolvedSharedModelsDirectory
      let key = "offline|\(directory?.standardizedFileURL.path ?? "")|\(componentId)"
      try await hydrationCoalescer.hydrate(key) {
        try await performOfflineHydration(componentId, in: directory, telemetry: telemetry)
      }
    } else {
      try await hydrationCoalescer.hydrate(componentId) {
        try await performHydration(componentId, session: session, telemetry: telemetry)
      }
    }
  }

  /// Does the actual manifest fetch + descriptor rebuild + registry replace.
  /// Called from within the coalescer so only one runs per componentId at a time.
  private static func performHydration(
    _ componentId: String,
    session: URLSession,
    telemetry: (any AcervoTelemetryReporter)? = nil
  ) async throws {
    guard let existing = ComponentRegistry.shared.component(componentId) else {
      throw AcervoError.componentNotRegistered(componentId)
    }

    let manifest = try await AcervoDownloader.downloadManifest(
      for: existing.repoId,
      session: session,
      telemetry: telemetry
    )
    applyHydration(existing, manifest: manifest)
  }

  /// Offline counterpart of `performHydration`: rebuilds the descriptor
  /// from the manifest stored next to the model's files. Never touches the
  /// network.
  private static func performOfflineHydration(
    _ componentId: String,
    in baseDirectory: URL?,
    telemetry: (any AcervoTelemetryReporter)? = nil
  ) async throws {
    guard let existing = ComponentRegistry.shared.component(componentId) else {
      throw AcervoError.componentNotRegistered(componentId)
    }
    guard let baseDirectory,
      let manifest = validatedLocalManifest(for: existing.repoId, in: baseDirectory)
    else {
      if let telemetry {
        await telemetry.capture(
          .errorThrown(
            phase: .offlineMode,
            errorDescription:
              "Hydration blocked: offline mode is active and no valid local manifest exists",
            modelID: existing.repoId,
            fileName: nil
          ))
      }
      throw AcervoError.offlineModeActive
    }
    applyHydration(existing, manifest: manifest)
  }

  /// Loads the manifest stored in `{baseDirectory}/{slug(modelId)}/` and
  /// applies the same checks `AcervoDownloader.downloadManifest` applies to a
  /// fetched one: supported version, matching model id, valid checksum.
  /// Returns `nil` when there is none or it fails a check. No network.
  static func validatedLocalManifest(for modelId: String, in baseDirectory: URL) -> CDNManifest? {
    let modelDir = baseDirectory.appendingPathComponent(slugify(modelId))
    guard
      let manifest = ValidityOracle.loadLocalManifestEitherShape(
        modelId: modelId,
        modelDir: modelDir,
        baseDirectory: baseDirectory
      ),
      (try? manifest.validate(for: modelId)) != nil,
      manifest.verifyChecksum()
    else {
      return nil
    }
    return manifest
  }

  /// Rebuilds `existing` with the manifest's file list and replaces it in
  /// the registry.
  private static func applyHydration(_ existing: ComponentDescriptor, manifest: CDNManifest) {
    let componentId = existing.id
    // Drift warning: compare pre-existing declared file count against manifest.
    if existing.isHydrated && existing.files.count != manifest.files.count {
      let message =
        "[SwiftAcervo] Manifest drift detected for \(componentId): declared \(existing.files.count) files, manifest has \(manifest.files.count) files. Using manifest."
      FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    // NOTE: Hydration replaces `files` with the full manifest. Bundle descriptors
    // (multiple components sharing one repoId, each owning a file subset) MUST be
    // registered pre-hydrated using the explicit `files:` initializer; calling
    // hydrateComponent on a bundle descriptor will overwrite the declared file
    // subset with the full manifest, breaking per-component file scope (R1).
    // See ComponentDescriptor.init(id:type:displayName:repoId:files:...) for details.
    let hydratedFiles = manifest.files.map { entry in
      ComponentFile(
        relativePath: entry.path,
        expectedSizeBytes: entry.sizeBytes,
        sha256: entry.sha256
      )
    }
    let totalSize = hydratedFiles.reduce(Int64(0)) { $0 + ($1.expectedSizeBytes ?? 0) }

    let hydrated = ComponentDescriptor(
      id: existing.id,
      type: existing.type,
      displayName: existing.displayName,
      repoId: existing.repoId,
      files: hydratedFiles,
      estimatedSizeBytes: totalSize,
      minimumMemoryBytes: existing.minimumMemoryBytes,
      metadata: existing.metadata
    )

    ComponentRegistry.shared.replace(hydrated)
  }
}
