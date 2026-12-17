import CloudKit
import Foundation
import os

/// Pages through one whole zone and saves each page as it arrives. `fetch`
/// is the only way to the server, so the tests run this without CloudKit.
struct ZoneRefetch {
  struct Page {
    var records: [CKRecord]
    /// Looked up with the page: no `await` may split the page's transaction.
    var userId: String?
    /// The archived change token after this page.
    var token: Data
    var moreComing: Bool
  }

  let store: Store
  let zone: ZoneKey
  let fetch: (Data?) async throws -> Page
  /// Called after each page that wrote inbox rows.
  let onRows: () -> Void

  private var log: Logger { Logger(subsystem: "react-native-cloudkit", category: "refetch") }

  func run(resume: Bool) async throws {
    let began = Date()
    var pages = 0
    func seconds() -> String { String(format: "%.1f", Date().timeIntervalSince(began)) }
    do {
      var token = try await store.startRefetch(zone, resume ? .resume : .fresh)
      var restarted = false
      log.info("Refetch started (\(token == nil ? "fresh" : "resumed", privacy: .public))")
      while true {
        let page: Page
        do {
          page = try await fetch(token)
        } catch let error as CKError where error.code == .changeTokenExpired && !restarted {
          restarted = true
          token = try await store.startRefetch(zone, .restart)
          log.info("Refetch token expired after \(pages, privacy: .public) pages, started again")
          continue
        }
        let saved = try await store.saveRefetchPage(
          zone, records: page.records, userId: page.userId, nextToken: page.moreComing ? page.token : nil)
        /* The zone was deleted, purged or reset while the page was on its way. */
        guard let wroteRows = saved else {
          log.info("Refetch stopped, the zone was cleared")
          break
        }
        pages += 1
        if wroteRows { onRows() }
        if !page.moreComing { break }
        token = page.token
      }
      await store.endRefetch(zone)
      log.info("Refetch ended: \(pages, privacy: .public) pages in \(seconds(), privacy: .public) s")
    } catch {
      await store.endRefetch(zone)
      let code = (error as? CKError)?.code
      if code == .zoneNotFound { try? await store.clearRefetchToken(zone) }
      log.error(
        "Refetch failed: error \(code?.rawValue ?? -1, privacy: .public) after \(pages, privacy: .public) pages in \(seconds(), privacy: .public) s")
      throw error
    }
  }
}

/// Lets one refetch run per zone.
///
/// A call that resumes joins the last one in line: it wants the pages that
/// are left. A fresh call cannot join one that has begun, because the app may
/// have emptied its copy after the first pages. It waits for that one to end.
/// Fresh calls that wait for the same one share one run.
final class RefetchQueue: @unchecked Sendable {
  private final class Run {
    var begun = false
    var task: Task<Void, Error>!
  }

  private let lock = NSLock()
  private var last: [ZoneKey: Run] = [:]

  func run(_ zone: ZoneKey, resume: Bool, _ body: @escaping () async throws -> Void) async throws {
    try await enqueue(zone, resume: resume, body).value
  }

  private func enqueue(
    _ zone: ZoneKey, resume: Bool, _ body: @escaping () async throws -> Void
  ) -> Task<Void, Error> {
    lock.lock()
    defer { lock.unlock() }
    let previous = last[zone]
    if let previous, resume || !previous.begun { return previous.task }
    let run = Run()
    run.task = Task {
      _ = await previous?.task.result
      self.begin(run)
      defer { self.end(run, zone) }
      try await body()
    }
    last[zone] = run
    return run.task
  }

  private func begin(_ run: Run) {
    lock.lock()
    run.begun = true
    lock.unlock()
  }

  private func end(_ run: Run, _ zone: ZoneKey) {
    lock.lock()
    if last[zone] === run { last[zone] = nil }
    lock.unlock()
  }
}
