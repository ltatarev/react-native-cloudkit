import Foundation
import Network

/// The two directions of sync. An error in one says nothing about the other:
/// a fetch still works while the iCloud storage is full.
enum SyncPass: Hashable, Sendable {
  case fetch, send
}

/// Turns engine activity and errors into the `syncStatus` event:
/// `syncing`, `idle` with a last-synced time, or `waiting` with a reason.
///
/// Sync state never rejects a write. The write waits in the outbox, and this
/// says why. A path monitor reports `offline` at once and clears it when the
/// network comes back.
///
/// Each scope and direction keeps its own `waiting` state. The next pass of
/// the same scope and direction that ends without an error clears it.
final class SyncStatusTracker: @unchecked Sendable {
  private struct Slot: Hashable {
    var scope: Scope
    var pass: SyncPass
  }

  private struct Entry {
    var state: Waiting
    /// Tells a throttle timer if its own state is still the current one.
    var id: Int
  }

  /// Which reason shows when more than one slot waits, most important first.
  private static let priority: [WaitingReason] = [.noAccount, .quotaExceeded, .other, .offline, .throttled]

  private let lock = NSLock()
  private let events: EventHub
  private var active: [Slot: Int] = [:]
  private var failed: Set<Slot> = []
  private var waiting: [Slot: Entry] = [:]
  private var nextId = 0
  private var signedOut = false
  private var offline = false
  private var lastSyncedAt: Double?
  private var lastPayload: String?
  private let monitor = NWPathMonitor()
  var onOnline: (() -> Void)?

  /// The tests pass `monitorsNetwork: false` and call `setOffline` themselves.
  init(events: EventHub, monitorsNetwork: Bool = true) {
    self.events = events
    guard monitorsNetwork else { return }
    monitor.pathUpdateHandler = { [weak self] path in
      self?.setOffline(path.status != .satisfied)
    }
    monitor.start(queue: DispatchQueue(label: "react-native-cloudkit.path"))
  }

  deinit { monitor.cancel() }

  func restore(lastSyncedAt: Double?) {
    lock.lock()
    self.lastSyncedAt = lastSyncedAt
    lock.unlock()
  }

  var lastSynced: Double? {
    lock.lock()
    defer { lock.unlock() }
    return lastSyncedAt
  }

  func begin(_ scope: Scope, _ pass: SyncPass) {
    let slot = Slot(scope: scope, pass: pass)
    lock.lock()
    /* A refetch can overlap a fetch of the engine. They count as one pass. */
    if active[slot, default: 0] == 0 { failed.remove(slot) }
    active[slot, default: 0] += 1
    lock.unlock()
    publish()
  }

  /// The end of a fetch or a send. A `waiting` state that an error set in
  /// this pass stays; a pass that ends without one clears it. A pass that ends
  /// offline proves nothing, so it clears nothing.
  func end(_ scope: Scope, _ pass: SyncPass) {
    let slot = Slot(scope: scope, pass: pass)
    lock.lock()
    active[slot] = max(0, (active[slot] ?? 0) - 1)
    if !offline {
      if active[slot] == 0, !failed.contains(slot) { waiting[slot] = nil }
      if active.values.allSatisfy({ $0 == 0 }), waiting.isEmpty, !signedOut {
        lastSyncedAt = Date().timeIntervalSince1970 * 1000
      }
    }
    lock.unlock()
    publish()
  }

  func wait(_ state: Waiting, _ scope: Scope, _ pass: SyncPass) {
    let slot = Slot(scope: scope, pass: pass)
    lock.lock()
    nextId += 1
    let id = nextId
    waiting[slot] = Entry(state: state, id: id)
    failed.insert(slot)
    lock.unlock()
    publish()
    if state.reason == .throttled, let seconds = state.retryAfter {
      /* The engine retries by itself. The state clears after the wait, unless
         a newer error replaced it. */
      DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
        self?.clear(slot, id: id)
      }
    }
  }

  private func clear(_ slot: Slot, id: Int) {
    lock.lock()
    if waiting[slot]?.id == id { waiting[slot] = nil }
    lock.unlock()
    publish()
  }

  /// The account changed, so the errors of the old one say nothing now. Only
  /// an account event ends the signed-out state: a pass does not.
  func accountChanged(signedOut: Bool) {
    lock.lock()
    self.signedOut = signedOut
    waiting = [:]
    lock.unlock()
    publish()
  }

  func setOffline(_ value: Bool) {
    lock.lock()
    let changed = offline != value
    offline = value
    if !value { waiting = waiting.filter { $0.value.state.reason != .offline } }
    lock.unlock()
    guard changed else { return }
    publish()
    if !value { onOnline?() }
  }

  /// Call with the lock held.
  private func currentWaiting() -> Waiting? {
    if offline { return Waiting(reason: .offline) }
    if signedOut { return Waiting(reason: .noAccount) }
    for reason in Self.priority {
      let states = waiting.values.map(\.state).filter { $0.reason == reason }
      /* The longest wait, so the result does not depend on dictionary order. */
      if let state = states.max(by: { ($0.retryAfter ?? 0) < ($1.retryAfter ?? 0) }) { return state }
    }
    return nil
  }

  /// The current state as the event payload.
  func payload() -> String {
    lock.lock()
    defer { lock.unlock() }
    var object: [String: JSONValue]
    if let waiting = currentWaiting() {
      object = ["state": .string("waiting"), "reason": .string(waiting.reason.rawValue)]
      if let retry = waiting.retryAfter { object["retryAfter"] = .number(retry) }
    } else if active.values.contains(where: { $0 > 0 }) {
      object = ["state": .string("syncing")]
    } else {
      object = ["state": .string("idle")]
      if let lastSyncedAt { object["lastSyncedAt"] = .number(lastSyncedAt.rounded()) }
    }
    return JSONCoding.encode(object)
  }

  /// Emits only when the state changed.
  func publish() {
    let next = payload()
    lock.lock()
    let changed = next != lastPayload
    lastPayload = next
    lock.unlock()
    if changed { events.emit("syncStatus", next) }
  }
}
