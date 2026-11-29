// Acervo.swift
// SwiftAcervo
//
// Static API namespace for shared AI model discovery and management.
//
// Acervo ("collection" / "repository" in Portuguese) provides a single
// canonical location for AI models across the intrusive-memory
// ecosystem. All model path resolution, availability checks, discovery,
// and download operations are accessed through static methods
// on this enum.
//
// Usage:
//
//     import SwiftAcervo
//
//     let dir = Acervo.sharedModelsDirectory
//     let available = Acervo.isModelAvailable("mlx-community/Qwen2.5-7B-Instruct-4bit")
//

import Foundation

/// Static API namespace for shared AI model discovery and management.
///
/// `Acervo` is a caseless enum used purely as a namespace. All functionality
/// is provided through static properties and methods. For thread-safe
/// operations with per-model locking, see `AcervoManager`.
public enum Acervo {

  /// The current version of SwiftAcervo.
  public static let version = "0.25.0-dev"

  /// The name of the environment variable that gates outbound HTTP fetches.
  ///
  /// When this variable is set to `"1"` in the process environment, every
  /// SwiftAcervo code path that would otherwise contact the CDN refuses the
  /// fetch and throws ``AcervoError/offlineModeActive`` instead. Read paths
  /// that only touch the local filesystem (e.g. ``modelDirectory(for:)``,
  /// ``isModelAvailable(_:)``, ``isComponentReady(_:in:)``) are unaffected,
  /// and hydrating an un-hydrated component reads the manifest stored next
  /// to its files instead of fetching one (see ``hydrateComponent(_:telemetry:)``).
  ///
  /// To forbid network for one call or task tree rather than the whole
  /// process, use ``withOfflineMode(isolation:_:)``.
  ///
  /// Public for parity with ``appGroupEnvironmentVariable``,
  /// ``modelsDirectoryOverrideVariable``, and
  /// ``cdnBaseURLEnvironmentVariable`` — consumers that surface Acervo's
  /// configuration (help text, diagnostics, test harnesses) need to name all
  /// four without hardcoding string literals.
  public static let offlineModeEnvironmentVariable = "ACERVO_OFFLINE"

  /// `true` when SwiftAcervo must not touch the network: either the
  /// `ACERVO_OFFLINE` environment variable is set to `"1"`, or the current
  /// task runs inside ``withOfflineMode(isolation:_:)``.
  ///
  /// Evaluated on every read; tests can toggle the variable with
  /// `setenv` / `unsetenv` between cases. Other values (including the empty
  /// string, `"true"`, and `"yes"`) do **not** activate offline mode — only
  /// the literal string `"1"` does, matching the documented contract for
  /// downstream consumers.
  ///
  /// The two sources only ever add restrictions: a task-scoped scope cannot
  /// turn network back on in a process started with `ACERVO_OFFLINE=1`.
  public static var isOfflineModeActive: Bool {
    taskOfflineMode
      || ProcessInfo.processInfo.environment[offlineModeEnvironmentVariable] == "1"
  }

  /// Task-scoped offline flag set by ``withOfflineMode(isolation:_:)``.
  ///
  /// A `@TaskLocal`, so it is inherited by child tasks and unstructured
  /// `Task { }` blocks started inside the scope (but not by
  /// `Task.detached`), and by every SwiftAcervo call another package makes
  /// on the caller's behalf.
  @TaskLocal
  static var taskOfflineMode: Bool = false

  /// Runs `operation` with SwiftAcervo's network access forbidden for the
  /// current task and every task it creates (except detached ones).
  ///
  /// Inside the scope SwiftAcervo behaves as if `ACERVO_OFFLINE=1` were set,
  /// without touching process state, so other tasks keep their network
  /// access. Use it to wrap a call into another package that calls
  /// SwiftAcervo internally — for example a model loader that calls
  /// ``ensureComponentReady(_:progress:telemetry:)`` — so the load succeeds
  /// from the files already on disk and throws instead of downloading.
  ///
  /// Under offline mode:
  ///
  /// - Every manifest and file fetch throws ``AcervoError/offlineModeActive``
  ///   before any `URLSession` call.
  /// - Hydrating an un-hydrated descriptor reads the manifest stored in the
  ///   model's directory (`manifest.json`, or the legacy
  ///   `.acervo-manifest.json`), validated as a CDN manifest would be.
  ///   With no valid local manifest it throws
  ///   ``AcervoError/offlineModeActive``.
  /// - ``ensureComponentReady(_:progress:telemetry:)`` returns when every
  ///   declared file is on disk at its recorded size, and otherwise throws
  ///   ``AcervoError/offlineModeActive`` instead of downloading.
  ///
  /// ```swift
  /// let model = try await Acervo.withOfflineMode {
  ///     try await SomeLoader.load(componentId: "qwen3-tts-1.7b")
  /// }
  /// ```
  ///
  /// - Parameter operation: The work to run with network access forbidden.
  /// - Returns: Whatever `operation` returns.
  public static func withOfflineMode<T>(
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws -> T
  ) async rethrows -> T {
    try await $taskOfflineMode.withValue(true, operation: operation, isolation: isolation)
  }
}
