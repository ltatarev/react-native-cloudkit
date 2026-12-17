import CloudKit
import Foundation
import os

/// The `CKSyncEngine` delegate for one database. There are two: the private
/// database and the shared database (contract D1). Store rows are keyed by
/// scope, so both run the same code.
///
/// The delegate never calls into JS. It writes to the store and emits events.
final class SyncEngineHost: CKSyncEngineDelegate, @unchecked Sendable {
  let scope: Scope
  private unowned let runtime: CloudKitRuntime
  private(set) var engine: CKSyncEngine!
  private let log = Logger(subsystem: "react-native-cloudkit", category: "sync")

  init(scope: Scope, runtime: CloudKitRuntime, database: CKDatabase, state: Data?) {
    self.scope = scope
    self.runtime = runtime
    let serialization = state.flatMap {
      try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
    }
    var configuration = CKSyncEngine.Configuration(
      database: database, stateSerialization: serialization, delegate: self)
    configuration.automaticallySync = true
    engine = CKSyncEngine(configuration)
  }

  private var store: Store { runtime.store }

  // MARK: queueing

  func queueSave(_ keys: [RecordKey]) {
    engine.state.add(pendingRecordZoneChanges: keys.map { .saveRecord(RecordCodec.recordID(for: $0)) })
  }

  func queueDelete(_ keys: [RecordKey]) {
    engine.state.add(pendingRecordZoneChanges: keys.map { .deleteRecord(RecordCodec.recordID(for: $0)) })
  }

  func queueZoneSave(_ zone: ZoneKey) {
    engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: RecordCodec.zoneID(for: zone)))])
  }

  func queueZoneDelete(_ zone: ZoneKey) {
    engine.state.add(pendingDatabaseChanges: [.deleteZone(RecordCodec.zoneID(for: zone))])
  }

  // MARK: delegate

  func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
    do {
      switch event {
      case .stateUpdate(let update):
        let data = try JSONEncoder().encode(update.stateSerialization)
        try await store.setEngineState(scope, data)
      case .accountChange(let change):
        await handleAccountChange(change)
      case .fetchedDatabaseChanges(let changes):
        try await handleFetchedDatabaseChanges(changes)
      case .fetchedRecordZoneChanges(let changes):
        try await handleFetchedRecordZoneChanges(changes)
      case .sentRecordZoneChanges(let sent):
        try await handleSentRecordZoneChanges(sent)
      case .sentDatabaseChanges(let sent):
        for failure in sent.failedZoneSaves {
          report(failure.error)
        }
      case .willFetchChanges, .willSendChanges:
        runtime.status.begin(scope)
      case .didFetchChanges, .didSendChanges:
        runtime.status.end(scope)
        await runtime.persistLastSynced()
      case .willFetchRecordZoneChanges, .didFetchRecordZoneChanges:
        break
      @unknown default:
        break
      }
    } catch {
      log.error("Sync event failed in \(self.scope.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
    }
  }

  func nextRecordZoneChangeBatch(
    _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
  ) async -> CKSyncEngine.RecordZoneChangeBatch? {
    let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
    guard !pending.isEmpty else { return nil }
    let store = self.store
    let scope = self.scope
    guard let types = try? await store.recordTypes() else { return nil }
    /* The outbox decides what is sent. The engine's list can be behind it: a
       change queued from an older read of the outbox can replace a newer one. */
    var stale: [CKSyncEngine.PendingRecordZoneChange] = []
    var corrected: [CKSyncEngine.PendingRecordZoneChange] = []
    var withoutRow: [CKRecord.ID] = []
    var batch: [CKSyncEngine.PendingRecordZoneChange] = []
    var seen: Set<CKSyncEngine.PendingRecordZoneChange> = []
    var records: [CKRecord.ID: CKRecord] = [:]
    for change in pending {
      let recordID: CKRecord.ID
      switch change {
      case .saveRecord(let id), .deleteRecord(let id): recordID = id
      @unknown default: continue
      }
      let key = RecordCodec.key(for: recordID, scope: scope)
      let row: OutboxRow?
      do {
        row = try await store.outbox(key)
      } catch {
        /* The store could not answer. The change stays pending. */
        continue
      }
      /* A change with no outbox row has nothing to send. */
      guard let row else {
        stale.append(change)
        withoutRow.append(recordID)
        continue
      }
      let wanted: CKSyncEngine.PendingRecordZoneChange
      switch row.op {
      case .save:
        guard let config = types[row.recordType] else {
          stale.append(change)
          continue
        }
        let systemFields = try? await store.known(key)?.systemFields
        records[recordID] = RecordCodec.build(row, systemFields: systemFields, config: config)
        wanted = .saveRecord(recordID)
      case .delete:
        wanted = .deleteRecord(recordID)
      }
      if wanted != change {
        stale.append(change)
        corrected.append(wanted)
      }
      if seen.insert(wanted).inserted { batch.append(wanted) }
    }
    if !stale.isEmpty { syncEngine.state.remove(pendingRecordZoneChanges: stale) }
    /* The app can write a row after the read above and queue it before the
       removal, which then drops it. A row that exists now is queued again. */
    for recordID in withoutRow {
      guard let row = try? await store.outbox(RecordCodec.key(for: recordID, scope: scope)) else { continue }
      corrected.append(row.op == .save ? .saveRecord(recordID) : .deleteRecord(recordID))
    }
    if !corrected.isEmpty { syncEngine.state.add(pendingRecordZoneChanges: corrected) }
    guard !batch.isEmpty else { return nil }
    return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batch) { [records] in records[$0] }
  }

  // MARK: account

  private func handleAccountChange(_ event: CKSyncEngine.Event.AccountChange) async {
    /* Both engines see the change. The private engine speaks for both. */
    guard scope == .private else { return }
    switch event.changeType {
    case .signIn(let current):
      await runtime.accountSignedIn(userId: current.recordName)
    case .signOut:
      await runtime.accountSignedOut()
    case .switchAccounts(_, let current):
      await runtime.accountSwitched(userId: current.recordName)
    @unknown default:
      break
    }
  }

  // MARK: fetched

  private func handleFetchedDatabaseChanges(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) async throws {
    for modification in changes.modifications {
      let zone = RecordCodec.zoneKey(for: modification.zoneID, scope: scope)
      if try await !store.zoneExists(zone) {
        try await store.upsertZone(zone, doNotSync: false)
      }
    }
    for deletion in changes.deletions {
      let zone = RecordCodec.zoneKey(for: deletion.zoneID, scope: scope)
      if scope == .shared {
        /* A zone gone from the shared database: the owner stopped sharing,
           or removed this participant. A zone this user left on purpose is
           not news. */
        let leaving = runtime.consumeLeaving(zone)
        try await store.clearZone(zone)
        if !leaving { try await appendZoneDeleted(zone, reason: "shareEnded") }
        continue
      }
      switch deletion.reason {
      case .deleted:
        try await store.clearZone(zone)
        try await appendZoneDeleted(zone, reason: "deleted")
      case .purged:
        /* Local data stays, and nothing is uploaded again until `ensureZone`. */
        try await store.clearZone(zone, keepZoneRow: true)
        try await store.upsertZone(zone, doNotSync: true)
        try await appendZoneDeleted(zone, reason: "purged")
      case .encryptedDataReset:
        /* The one "send everything" signal: the zone comes back empty. */
        let keys = try await store.knownKeys(in: zone)
        try await store.clearZone(zone, keepZoneRow: true)
        queueZoneSave(zone)
        log.info("Zone \(zone.zone, privacy: .public) reset (\(keys.count) records to send again)")
        try await appendZoneDeleted(zone, reason: "encryptedDataReset")
      @unknown default:
        try await store.clearZone(zone)
        try await appendZoneDeleted(zone, reason: "deleted")
      }
    }
    if !changes.deletions.isEmpty { runtime.events.emit("inboxChanged") }
  }

  private func appendZoneDeleted(_ zone: ZoneKey, reason: String) async throws {
    try await store.appendInbox(
      kind: "zoneDeleted",
      payloadJson: JSONCoding.encode(["zone": RecordCodec.zoneJSON(zone), "reason": .string(reason)]))
  }

  private func handleFetchedRecordZoneChanges(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) async throws {
    let types = try await store.recordTypes()
    var wrote = try await ingest(changes.modifications.map(\.record))
    for deletion in changes.deletions {
      guard types[deletion.recordType] != nil else { continue }
      let key = RecordCodec.key(for: deletion.recordID, scope: scope)
      try await store.clearKnown(key)
      try await store.clearOutbox(key)
      try await store.appendInbox(
        kind: "delete",
        payloadJson: RecordCodec.refPayload(key, extra: ["recordType": .string(deletion.recordType)]))
      wrote = true
    }
    if wrote { runtime.events.emit("inboxChanged") }
  }

  /// Writes fetched records to the store and the inbox. A normal fetch and
  /// `refetchZone` both use it. Returns whether it wrote an inbox row.
  func ingest(_ records: [CKRecord]) async throws -> Bool {
    let types = try await store.recordTypes()
    let userId = await runtime.cachedUserId()
    var wrote = false
    for record in records {
      /* The zone's CKShare, and any type the app did not declare, stay out. */
      guard let config = types[record.recordType] else { continue }
      let key = RecordCodec.key(for: record.recordID, scope: scope)
      var (fields, times) = FieldCodec.read(record, config: config)
      /* A local edit waits for this record: merge it now, by the policy, so
         the app and the next send agree. */
      if let pending = try await store.outbox(key), pending.op == .save {
        let result = ConflictPolicy.resolve(
          server: fields, serverTimes: times, client: pending.fields, clientTimes: pending.times,
          policy: config.policy)
        fields = result.fields
        times = result.times
        let merged = OutboxRow(key: key, recordType: record.recordType, fields: fields, times: times, op: .save)
        try await store.replaceOutbox(pending, with: result.winner == .server ? nil : merged)
      }
      try await store.setKnown(
        key,
        KnownRecord(recordType: record.recordType, systemFields: RecordCodec.archive(record), fields: fields, times: times))
      try await store.appendInbox(
        kind: "upsert",
        payloadJson: RecordCodec.upsertPayload(
          key: key, recordType: record.recordType, fields: fields, record: record, userId: userId))
      wrote = true
    }
    return wrote
  }

  // MARK: sent

  private func handleSentRecordZoneChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) async throws {
    let types = try await store.recordTypes()
    let userId = await runtime.cachedUserId()
    var wroteInbox = false
    var requeue: [RecordKey] = []

    for record in sent.savedRecords {
      let key = RecordCodec.key(for: record.recordID, scope: scope)
      let row = try await store.outbox(key)
      let config = types[record.recordType]
      let (fields, times) = config.map { FieldCodec.read(record, config: $0) } ?? (row?.fields ?? [:], row?.times ?? [:])
      try await store.setKnown(
        key, KnownRecord(recordType: record.recordType, systemFields: RecordCodec.archive(record), fields: fields, times: times))
      /* Clear the row only if no newer save replaced it while this one flew.
         A newer one is queued again: the engine dropped this record's pending
         change when the older save succeeded. Equal times mean the same save,
         so a value that iCloud returns in another form is not sent forever. */
      if let row, row.op == .save {
        let delivered =
          row.times == times
          || config.map { FieldCodec.holds(fields, row.fields, config: $0) } ?? (row.fields == fields)
        var cleared = false
        if delivered { cleared = try await store.replaceOutbox(row, with: nil) }
        if !cleared { requeue.append(key) }
      }
    }

    for recordID in sent.deletedRecordIDs {
      let key = RecordCodec.key(for: recordID, scope: scope)
      try await store.clearKnown(key)
      if let row = try await store.outbox(key) {
        /* A save made while the delete flew is sent as a new record. */
        var cleared = false
        if row.op == .delete { cleared = try await store.replaceOutbox(row, with: nil) }
        if !cleared { requeue.append(key) }
      }
    }

    for failure in sent.failedRecordSaves {
      let record = failure.record
      let key = RecordCodec.key(for: record.recordID, scope: scope)
      switch failure.error.code {
      case .serverRecordChanged:
        guard let server = failure.error.serverRecord, let config = types[record.recordType],
          let row = try await store.outbox(key)
        else { break }
        let (serverFields, serverTimes) = FieldCodec.read(server, config: config)
        let result = ConflictPolicy.resolve(
          server: serverFields, serverTimes: serverTimes, client: row.fields, clientTimes: row.times,
          policy: config.policy)
        try await store.setKnown(
          key,
          KnownRecord(recordType: record.recordType, systemFields: RecordCodec.archive(server), fields: serverFields, times: serverTimes))
        /* The app deleted the record while this save flew. The delete is
           newer, and it has no fields to merge: it stays and is sent. */
        if row.op == .delete {
          requeue.append(key)
          break
        }
        let merged = OutboxRow(
          key: key, recordType: record.recordType, fields: result.fields, times: result.times, op: .save)
        let replaced = try await store.replaceOutbox(row, with: result.winner == .server ? nil : merged)
        if !replaced || result.winner != .server { requeue.append(key) }
        /* The app holds the client values. Tell it what the record is now. */
        if result.winner != .client {
          try await store.appendInbox(
            kind: "upsert",
            payloadJson: RecordCodec.upsertPayload(
              key: key, recordType: record.recordType, fields: result.fields, record: server, userId: userId))
        }
        try await store.appendInbox(
          kind: "conflictResolved",
          payloadJson: RecordCodec.refPayload(key, extra: ["winner": .string(result.winner.rawValue)]))
        wroteInbox = true
      case .zoneNotFound:
        if scope == .private {
          queueZoneSave(key.zoneKey)
          requeue.append(key)
        } else {
          /* A shared zone that is gone: the share ended. The fetch reports it. */
          try await store.clearOutbox(key)
        }
      case .unknownItem:
        /* The server lost the record. Send it as new. */
        if var known = try await store.known(key) {
          known.systemFields = nil
          try await store.setKnown(key, known)
        }
        requeue.append(key)
      case .permissionFailure:
        /* A read-only participant. The write stays in the outbox, and the
           app hears about this one record. Nothing else stops. */
        try await store.appendInbox(
          kind: "writeFailed", payloadJson: RecordCodec.refPayload(key, extra: ["reason": .string("permission")]))
        wroteInbox = true
      case .batchRequestFailed:
        requeue.append(key)
      default:
        /* A record error that is not retried here stays in the outbox. The
           next launch queues it again (`requeueOutbox`), so it is retried
           once a launch, not lost and not in a tight loop. */
        report(failure.error)
        if ErrorMap.waiting(for: failure.error) != nil { requeue.append(key) }
      }
    }

    for (recordID, error) in sent.failedRecordDeletes {
      let key = RecordCodec.key(for: recordID, scope: scope)
      let row = try await store.outbox(key)
      if error.code == .unknownItem || error.code == .zoneNotFound {
        /* Already gone. A save made while the delete flew is sent as new. */
        try await store.clearKnown(key)
        if let row {
          var cleared = false
          if row.op == .delete { cleared = try await store.replaceOutbox(row, with: nil) }
          if !cleared { requeue.append(key) }
        }
      } else {
        report(error)
        let retry = error.code == .batchRequestFailed || ErrorMap.waiting(for: error) != nil
        if retry || row?.op == .save { requeue.append(key) }
      }
    }

    if !requeue.isEmpty { queueSave(requeue) }
    if wroteInbox { runtime.events.emit("inboxChanged") }
  }

  private func report(_ error: Error) {
    if let waiting = ErrorMap.waiting(for: error) {
      runtime.status.wait(waiting)
    }
    let code = (error as? CKError)?.code.rawValue ?? -1
    log.error("CloudKit error \(code, privacy: .public) in \(self.scope.rawValue, privacy: .public)")
  }
}
