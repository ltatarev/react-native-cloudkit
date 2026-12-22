import CloudKit
import Foundation
import SQLite3

// Swift tests for `ios/Core`, the store, the sync status and the refetch paging. Run with `yarn test:swift`. The files are
// compiled for macOS with the system toolchain, so no simulator is needed.

var failures = 0
var passes = 0

func check(_ condition: @autoclosure () -> Bool, _ name: String, line: Int = #line) {
  if condition() {
    passes += 1
  } else {
    failures += 1
    print("✗ \(name) (line \(line))")
  }
}

// MARK: SyncStatusTracker

do {
  func tracker() -> SyncStatusTracker { SyncStatusTracker(events: EventHub(), monitorsNetwork: false) }
  func shows(_ tracker: SyncStatusTracker, _ text: String) -> Bool { tracker.payload().contains("\"\(text)\"") }
  func run(_ tracker: SyncStatusTracker, _ scope: Scope, _ pass: SyncPass, error: Waiting? = nil) {
    tracker.begin(scope, pass)
    if let error { tracker.wait(error, scope, pass) }
    tracker.end(scope, pass)
  }

  let quota = tracker()
  run(quota, .private, .send, error: Waiting(reason: .quotaExceeded))
  check(shows(quota, "quotaExceeded"), "a quota error stays after its own pass")
  check(quota.lastSynced == nil, "a failed pass is not a sync")
  run(quota, .private, .fetch)
  check(shows(quota, "quotaExceeded"), "a fetch does not clear a quota error")
  run(quota, .shared, .send)
  check(shows(quota, "quotaExceeded"), "a send in the other scope does not clear a quota error")
  quota.setOffline(true)
  run(quota, .private, .send)
  quota.setOffline(false)
  check(shows(quota, "quotaExceeded"), "a send that ends offline does not clear a quota error")
  run(quota, .private, .send, error: Waiting(reason: .quotaExceeded))
  check(shows(quota, "quotaExceeded"), "a second quota error stays")
  run(quota, .private, .send)
  check(shows(quota, "idle") && quota.lastSynced != nil, "a send that works clears a quota error")

  for reason in [WaitingReason.other, .noAccount, .offline, .throttled] {
    let status = tracker()
    /* `syncNow` reports its error after the pass ended. */
    run(status, .private, .fetch)
    status.wait(Waiting(reason: reason), .private, .fetch)
    check(shows(status, reason.rawValue), "\(reason) shows")
    run(status, .private, .fetch)
    check(shows(status, "idle"), "a fetch that works clears \(reason)")
  }

  let overlap = tracker()
  overlap.begin(.private, .fetch)
  overlap.begin(.private, .fetch)
  overlap.wait(Waiting(reason: .other), .private, .fetch)
  overlap.end(.private, .fetch)
  overlap.end(.private, .fetch)
  check(shows(overlap, "other"), "an error in one of two overlapping fetches stays")

  let account = tracker()
  account.accountChanged(signedOut: true)
  run(account, .private, .send)
  check(shows(account, "noAccount") && account.lastSynced == nil, "a pass does not end the signed-out state")
  account.accountChanged(signedOut: false)
  check(shows(account, "idle"), "a sign-in ends the signed-out state")
  account.wait(Waiting(reason: .quotaExceeded), .private, .send)
  account.accountChanged(signedOut: false)
  check(shows(account, "idle"), "an account switch clears the old account's error")

  let timer = tracker()
  timer.wait(Waiting(reason: .throttled, retryAfter: 0.1), .private, .send)
  timer.wait(Waiting(reason: .quotaExceeded), .private, .send)
  let throttled = tracker()
  throttled.wait(Waiting(reason: .throttled, retryAfter: 0.1), .private, .send)
  check(shows(throttled, "throttled"), "throttled shows until its timer ends")
  try await Task.sleep(nanoseconds: 500_000_000)
  check(shows(timer, "quotaExceeded"), "an old throttle timer does not clear a newer error")
  check(shows(throttled, "idle"), "a throttle timer clears its own state")
}

// MARK: ConflictPolicy

do {
  let server: Fields = ["title": .string("Old"), "body": .string("B from server")]
  let serverTimes: FieldTimes = ["title": 100, "body": 300]
  let client: Fields = ["title": .string("A from client"), "body": .string("Old body")]
  let clientTimes: FieldTimes = ["title": 200, "body": 100]

  let merged = ConflictPolicy.resolve(
    server: server, serverTimes: serverTimes, client: client, clientTimes: clientTimes, policy: .fieldMerge)
  check(merged.fields["title"] == .string("A from client"), "fieldMerge keeps the newer title")
  check(merged.fields["body"] == .string("B from server"), "fieldMerge keeps the newer body")
  check(merged.times == ["title": 200, "body": 300], "fieldMerge keeps the newer times")
  check(merged.winner == .merged, "fieldMerge with both sides is merged")

  let tie = ConflictPolicy.resolve(
    server: ["t": .string("s")], serverTimes: ["t": 5], client: ["t": .string("c")], clientTimes: ["t": 5],
    policy: .fieldMerge)
  check(tie.fields["t"] == .string("s") && tie.winner == .server, "a tie goes to the server")

  let clientOnly = ConflictPolicy.resolve(
    server: ["t": .string("s")], serverTimes: ["t": 1], client: ["t": .string("c")], clientTimes: ["t": 9],
    policy: .fieldMerge)
  check(clientOnly.winner == .client, "all client fields newer is client")

  let serverWins = ConflictPolicy.resolve(
    server: server, serverTimes: serverTimes, client: client, clientTimes: clientTimes, policy: .serverWins)
  check(serverWins.fields == server && serverWins.winner == .server, "serverWins takes the server")

  let clientWins = ConflictPolicy.resolve(
    server: server, serverTimes: serverTimes, client: client, clientTimes: clientTimes, policy: .clientWins)
  check(clientWins.fields == client && clientWins.winner == .client, "clientWins takes the client")
}

// MARK: stamp

do {
  let known: Fields = ["title": .string("a"), "body": .string("b")]
  let times = ConflictPolicy.stamp(
    fields: ["title": .string("a"), "body": .string("changed")], known: known,
    knownTimes: ["title": 10, "body": 10], now: 99)
  check(times == ["title": 10, "body": 99], "stamp only moves the changed field")

  let fresh = ConflictPolicy.stamp(fields: ["title": .string("a")], known: [:], knownTimes: [:], now: 5)
  check(fresh == ["title": 5], "stamp times a field it never saw")
}

// MARK: ErrorMap

do {
  check(ErrorMap.waiting(for: CKError(.networkUnavailable))?.reason == .offline, "network → offline")
  check(ErrorMap.waiting(for: CKError(.quotaExceeded))?.reason == .quotaExceeded, "quota → quotaExceeded")
  check(ErrorMap.waiting(for: CKError(.notAuthenticated))?.reason == .noAccount, "auth → noAccount")
  let limited = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 30.0])
  check(ErrorMap.waiting(for: limited) == Waiting(reason: .throttled, retryAfter: 30), "rate limit → throttled 30")
  check(ErrorMap.waiting(for: CKError(.zoneBusy))?.reason == .throttled, "zone busy → throttled")
  check(ErrorMap.waiting(for: CKError(.participantMayNeedVerification))?.reason == .other, "verification → other")
  check(ErrorMap.waiting(for: CKError(.serverRecordChanged)) == nil, "a conflict does not stop sync")
  check(ErrorMap.waiting(for: CKError(.permissionFailure)) == nil, "a permission failure does not stop sync")
}

// MARK: RNCKError

do {
  // Nitro sends `String(describing:)` to JS, and `toCloudKitError` reads the code from it.
  let error: Error = RNCKError(.recordTooLarge, "Record n1 is over 1 MB.")
  let text = "[RNCK:recordTooLarge] Record n1 is over 1 MB."
  check(String(describing: error) == text, "the text for JS starts with the code")
  check(error.localizedDescription == text, "localizedDescription has the same text")
  let wrapped: Error = RNCKError.wrap(CKError(.notAuthenticated))
  check(String(describing: wrapped).hasPrefix("[RNCK:cloudKit] CKErrorDomain 9:"), "a wrapped CloudKit error keeps its code")
}

// MARK: Validation

do {
  func throwsCode(_ code: RNCKError.Code, _ run: () throws -> Void) -> Bool {
    do { try run(); return false } catch let error as RNCKError { return error.code == code } catch { return false }
  }
  check(throwsCode(.invalidName) { try Validation.checkName("zone", "_x") }, "leading underscore")
  check(throwsCode(.invalidName) { try Validation.checkName("zone", "") }, "empty name")
  check(throwsCode(.invalidName) { try Validation.checkName("zone", String(repeating: "a", count: 256)) }, "long name")
  check(throwsCode(.invalidName) { try Validation.checkName("zone", "naïve") }, "non-ASCII name")
  check(!throwsCode(.invalidName) { try Validation.checkName("record", "take-_abc-movie-1") }, "user id after a prefix")

  let note = RecordTypeConfig(fields: ["title": .string, "rank": .int], conflict: nil)
  check(throwsCode(.invalidField) { try Validation.checkRecordTypes(["Note": RecordTypeConfig(fields: ["RNCK_x": .string])]) }, "reserved prefix")
  check(throwsCode(.invalidField) { try Validation.checkRecordTypes(["Note": RecordTypeConfig(fields: ["1x": .string])]) }, "digit first")
  check(!throwsCode(.invalidField) { try Validation.checkRecordTypes(["Note": note]) }, "a good config")
  check(throwsCode(.invalidField) { try Validation.checkFields(["rank": .number(1.5)], recordType: "Note", config: note) }, "int refuses a fraction")
  check(throwsCode(.invalidField) { try Validation.checkFields(["other": .string("x")], recordType: "Note", config: note) }, "undeclared field")
  check(note.policy == .fieldMerge, "fieldMerge is the default")
}

// MARK: FieldCodec

do {
  let config = RecordTypeConfig(
    fields: ["title": .string, "rank": .int, "score": .double, "done": .bool, "due": .date, "tags": .stringList])
  let record = CKRecord(recordType: "Note")
  let fields: Fields = [
    "title": .string("t"), "rank": .number(3), "score": .number(1.5), "done": .bool(true),
    "due": .number(1_700_000_000_000), "tags": .array([.string("a"), .string("b")]),
  ]
  FieldCodec.apply(fields, times: ["title": 1], to: record, config: config)
  check((record["rank"] as? NSNumber)?.int64Value == 3, "int is stored as Int64")
  check(record["due"] is Date, "date is stored as Date")
  let (read, times) = FieldCodec.read(record, config: config)
  check(read == fields, "fields read back unchanged")
  check(times == ["title": 1], "times read back unchanged")

  FieldCodec.apply(["title": .null], times: [:], to: record, config: config)
  check(record["title"] == nil, "null removes a field")
}

// MARK: FieldCodec.holds

do {
  let config = RecordTypeConfig(
    fields: ["title": .string, "rank": .int, "due": .date, "tags": .stringList])
  let sent: Fields = [
    "title": .string("t"), "due": .number(1_700_000_000_000.4), "tags": .array([]),
  ]
  let record = CKRecord(recordType: "Note")
  FieldCodec.apply(sent, times: [:], to: record, config: config)
  let (saved, _) = FieldCodec.read(record, config: config)

  check(saved != sent, "a saved record reads back with the fields the row left out")
  check(FieldCodec.holds(saved, sent, config: config), "a partial row is delivered")

  var newer = sent
  newer["title"] = .string("newer")
  check(!FieldCodec.holds(saved, newer, config: config), "a changed field is not delivered")

  newer = sent
  newer["rank"] = .number(1)
  check(!FieldCodec.holds(saved, newer, config: config), "an added field is not delivered")

  newer = sent
  newer["title"] = .null
  check(!FieldCodec.holds(saved, newer, config: config), "a removed field is not delivered")

  newer = sent
  newer["rank"] = .null
  check(FieldCodec.holds(saved, newer, config: config), "null matches a field the record does not have")

  newer = sent
  newer["old"] = .string("x")
  check(FieldCodec.holds(saved, newer, config: config), "an undeclared field is not compared")
}

// MARK: Store

do {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("rnck-test-\(UUID().uuidString).sqlite")
  let store = try Store(url: url)
  let key = RecordKey(scope: .private, owner: "", zone: "notes", name: "n1")

  try await store.setRecordTypes(["Note": RecordTypeConfig(fields: ["title": .string])])
  let types = try await store.recordTypes()
  check(types["Note"]?.fields["title"] == .string, "record types round-trip")

  try await store.enqueue(OutboxRow(key: key, recordType: "Note", fields: ["title": .string("a")], times: ["title": 1], op: .save))
  try await store.enqueue(OutboxRow(key: key, recordType: "Note", fields: ["title": .string("b")], times: ["title": 2], op: .save))
  let outbox = try await store.allOutbox()
  check(outbox.count == 1, "a newer save replaces the outbox row")
  check(outbox.first?.fields["title"] == .string("b"), "the newer fields win")

  let older = OutboxRow(key: key, recordType: "Note", fields: ["title": .string("a")], times: ["title": 1], op: .save)
  let clearedNewer = try await store.replaceOutbox(older, with: nil)
  let stillThere = try await store.outbox(key)
  check(!clearedNewer && stillThere == outbox.first, "an older answer does not clear a newer save")
  let deletion = OutboxRow(key: key, recordType: "Note", fields: [:], times: [:], op: .delete)
  try await store.enqueue(deletion)
  let overDelete = try await store.replaceOutbox(outbox[0], with: older)
  let keptDelete = try await store.outbox(key)
  check(!overDelete && keptDelete == deletion, "a merged save does not replace a newer delete")
  let clearedSame = try await store.replaceOutbox(deletion, with: nil)
  let gone = try await store.outbox(key)
  check(clearedSame && gone == nil, "an unchanged row is cleared")

  try await store.appendInbox(kind: "upsert", payloadJson: "{}")
  try await store.appendInbox(kind: "delete", payloadJson: "{}")
  let rows = try await store.drainInbox(limit: 10)
  check(rows.map(\.kind) == ["upsert", "delete"], "the inbox drains in order")
  let again = try await store.drainInbox(limit: 10)
  check(again.count == 2, "a drain does not remove rows")
  try await store.ackInbox([rows[0].id])
  let afterAck = try await store.drainInbox(limit: 10)
  check(afterAck.map(\.kind) == ["delete"], "an ack removes one row")

  try await store.ackInbox(afterAck.map(\.id))
  let notesZone = #"{"zone":{"scope":"private","name":"notes"},"recordName":"n1"}"#
  let otherZone = #"{"zone":{"scope":"private","name":"other"},"recordName":"n2"}"#
  let sharedNotes = #"{"zone":{"scope":"shared","name":"notes","owner":"_u1"},"recordName":"n3"}"#
  try await store.appendInbox(kind: "upsert", payloadJson: notesZone)
  try await store.appendInbox(kind: "upsert", payloadJson: otherZone)
  try await store.appendInbox(kind: "upsert", payloadJson: sharedNotes)
  let privateNotes = ZoneKey(scope: .private, owner: "", zone: "notes")
  let ofZone = try await store.drainInbox(limit: 10, filter: .zone(privateNotes))
  check(ofZone.map(\.payloadJson) == [notesZone], "a zone filter reads one zone of one scope")
  let ofShared = try await store.drainInbox(
    limit: 10, filter: .zone(ZoneKey(scope: .shared, owner: "_u1", zone: "notes")))
  check(ofShared.map(\.payloadJson) == [sharedNotes], "a zone filter matches the shared owner")
  let behind = try await store.drainInbox(limit: 1, filter: .namePrefix("oth"))
  check(behind.map(\.payloadJson) == [otherZone], "the limit counts only matching rows")
  let ofPrefix = try await store.drainInbox(limit: 10, filter: .namePrefix("not"))
  check(ofPrefix.map(\.payloadJson) == [notesZone, sharedNotes], "a prefix reads both scopes, in order")
  let wildcard = try await store.drainInbox(limit: 10, filter: .namePrefix("n_t"))
  let upper = try await store.drainInbox(limit: 10, filter: .namePrefix("NOT"))
  check(wildcard.isEmpty && upper.isEmpty, "a prefix is exact text")
  check(Store.pageSize(50) == 50 && Store.pageSize(0) == 1 && Store.pageSize(-.infinity) == 1, "a limit is at least 1")
  check(Store.pageSize(.infinity) == Int(Int32.max) && Store.pageSize(.nan) == 1, "a limit that is not finite does not trap")
  try await store.clearInbox(privateNotes)
  let leftAfterClear = try await store.drainInbox(limit: 10)
  check(leftAfterClear.map(\.payloadJson) == [otherZone, sharedNotes], "clearInbox drops only that zone's rows")
  try await store.clearInbox(ZoneKey(scope: .shared, owner: "_u1", zone: "notes"))
  let leftAfterShared = try await store.drainInbox(limit: 10)
  check(leftAfterShared.map(\.payloadJson) == [otherZone], "clearInbox matches the shared owner")

  let zone = ZoneKey(scope: .private, owner: "", zone: "notes")
  try await store.upsertZone(zone, doNotSync: true)
  let purged = try await store.isDoNotSync(zone)
  check(purged, "a purged zone is do-not-sync")
  try await store.setKnown(key, KnownRecord(recordType: "Note", systemFields: Data([1]), fields: [:], times: [:]))
  try await store.clearZone(zone, keepZoneRow: true)
  let queued = try await store.outbox(key)
  let known = try await store.known(key)
  check(queued == nil && known == nil, "clearing a zone drops its rows")
  let exists = try await store.zoneExists(zone)
  check(exists, "the zone row can stay")

  try await store.setEngineState(.shared, Data([7]))
  let state = try await store.engineState(.shared)
  check(state == Data([7]), "engine state round-trips")

  await store.destroy()
  check(!FileManager.default.fileExists(atPath: url.path), "destroy deletes the file")
} catch {
  failures += 1
  print("✗ store threw \(error)")
}

// MARK: refetch

/// The server's answer to one page request.
final class FakePages {
  var asked: [Data?] = []
  var rowEvents = 0
  var answer: (Int, Data?) async throws -> ZoneRefetch.Page = { _, _ in throw CKError(.internalError) }

  func refetch(_ store: Store, _ zone: ZoneKey) -> ZoneRefetch {
    ZoneRefetch(
      store: store, zone: zone,
      fetch: { token in
        self.asked.append(token)
        return try await self.answer(self.asked.count, token)
      },
      onRows: { self.rowEvents += 1 })
  }
}

func note(_ name: String, _ title: String, zone: ZoneKey, modified: Double? = nil) -> CKRecord {
  let record = CKRecord(
    recordType: "Note", recordID: CKRecord.ID(recordName: name, zoneID: RecordCodec.zoneID(for: zone)))
  record["title"] = title
  /* Only the server sets this date. The setter is private, and for tests only. */
  if let modified {
    record.perform(NSSelectorFromString("setModificationDate:"), with: Date(timeIntervalSince1970: modified))
  }
  return record
}

func page(_ records: [CKRecord], _ token: UInt8, more: Bool) -> ZoneRefetch.Page {
  ZoneRefetch.Page(records: records, userId: "_me", token: Data([token]), moreComing: more)
}

/// `kind name title` of each inbox row.
func inboxRows(_ store: Store) async throws -> [String] {
  try await store.drainInbox(limit: 100).map { row in
    let payload = try JSONSerialization.jsonObject(with: Data(row.payloadJson.utf8)) as? [String: Any]
    let title = (payload?["fields"] as? [String: Any])?["title"] as? String
    return [row.kind, payload?["recordName"] as? String, title].compactMap { $0 }.joined(separator: " ")
  }
}

func errorCode(_ body: () async throws -> Void) async -> CKError.Code? {
  do {
    try await body()
    return nil
  } catch {
    return (error as? CKError)?.code
  }
}

do {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("rnck-test-\(UUID().uuidString).sqlite")
  let store = try Store(url: url)
  try await store.setRecordTypes(["Note": RecordTypeConfig(fields: ["title": .string])])
  let zone = ZoneKey(scope: .private, owner: "", zone: "notes")
  func key(_ name: String) -> RecordKey { RecordKey(scope: .private, owner: "", zone: "notes", name: name) }
  let deleteRow = RecordCodec.refPayload(key("gone"))

  // An interrupted fetch, then a resume.
  try await store.appendInbox(kind: "upsert", payloadJson: RecordCodec.refPayload(key("old")))
  let first = FakePages()
  first.answer = { call, _ in
    if call == 3 { throw CKError(.networkFailure) }
    return page(call == 1 ? [note("a", "1", zone: zone)] : [], UInt8(call), more: true)
  }
  let failed = await errorCode { try await first.refetch(store, zone).run(resume: false) }
  var token = try await store.refetchToken(zone)
  var rows = try await inboxRows(store)
  check(failed == .networkFailure, "a fetch error is thrown")
  check(first.asked == [nil, Data([1]), Data([2])], "each page continues from the one before")
  check(token == Data([2]), "the token of the last saved page stays")
  check(rows == ["upsert a 1"], "a fresh start clears old rows, and a saved page is in the inbox")
  check(first.rowEvents == 1, "only a page that wrote rows emits")

  let second = FakePages()
  second.answer = { _, _ in page([note("b", "1", zone: zone)], 3, more: false) }
  try await second.refetch(store, zone).run(resume: true)
  token = try await store.refetchToken(zone)
  rows = try await inboxRows(store)
  check(second.asked == [Data([2])], "a resume asks from the saved token")
  check(rows == ["upsert a 1", "upsert b 1"], "a resume keeps the inbox")
  check(token == nil, "a finished refetch drops the token")

  // A token and its rows commit together.
  _ = try await store.startRefetch(zone, .fresh)
  _ = try await store.saveRefetchPage(zone, records: [note("a", "1", zone: zone)], userId: nil, nextToken: Data([1]))
  var raw: OpaquePointer?
  sqlite3_open(url.path, &raw)
  sqlite3_exec(
    raw, "CREATE TRIGGER no_token BEFORE INSERT ON meta BEGIN SELECT RAISE(ABORT, 'no'); END", nil, nil, nil)
  var threw = false
  do {
    _ = try await store.saveRefetchPage(zone, records: [note("c", "1", zone: zone)], userId: nil, nextToken: Data([2]))
  } catch { threw = true }
  sqlite3_exec(raw, "DROP TRIGGER no_token", nil, nil, nil)
  sqlite3_close(raw)
  token = try await store.refetchToken(zone)
  rows = try await inboxRows(store)
  let knownC = try await store.known(key("c"))
  check(threw && rows == ["upsert a 1"] && knownC == nil, "rows are rolled back when the token is not saved")
  check(token == Data([1]), "the token of the page before stays")

  // A fresh start and clearZone.
  let sharedZone = ZoneKey(scope: .shared, owner: "_u1", zone: "notes")
  _ = try await store.startRefetch(sharedZone, .fresh)
  _ = try await store.saveRefetchPage(sharedZone, records: [], userId: nil, nextToken: Data([9]))
  let none = try await store.startRefetch(zone, .fresh)
  token = try await store.refetchToken(zone)
  rows = try await inboxRows(store)
  check(none == nil && token == nil && rows.isEmpty, "a fresh start clears the token and the rows")
  _ = try await store.saveRefetchPage(zone, records: [], userId: nil, nextToken: Data([1]))
  try await store.clearZone(zone, keepZoneRow: true)
  token = try await store.refetchToken(zone)
  let sharedToken = try await store.refetchToken(sharedZone)
  check(token == nil && sharedToken == Data([9]), "clearZone drops the token of that zone only")
  let late = try await store.saveRefetchPage(
    zone, records: [note("a", "1", zone: zone)], userId: nil, nextToken: Data([2]))
  token = try await store.refetchToken(zone)
  rows = try await inboxRows(store)
  check(late == nil && token == nil && rows.isEmpty, "a page that arrives after clearZone writes nothing")

  // An expired token.
  _ = try await store.startRefetch(zone, .fresh)
  _ = try await store.saveRefetchPage(zone, records: [note("a", "1", zone: zone)], userId: nil, nextToken: Data([1]))
  try await store.appendInbox(kind: "delete", payloadJson: deleteRow)
  let expired = FakePages()
  expired.answer = { _, token in
    if token != nil { throw CKError(.changeTokenExpired) }
    return page([note("a", "2", zone: zone)], 5, more: false)
  }
  try await expired.refetch(store, zone).run(resume: true)
  rows = try await inboxRows(store)
  check(expired.asked == [Data([1]), nil], "an expired token starts again from zero")
  check(rows == ["delete gone", "upsert a 2"], "the restart drops old upserts and keeps a delete")
  let always = FakePages()
  always.answer = { _, _ in throw CKError(.changeTokenExpired) }
  let expiredTwice = await errorCode { try await always.refetch(store, zone).run(resume: true) }
  check(expiredTwice == .changeTokenExpired && always.asked.count == 2, "the restart happens once")

  // A missing zone.
  _ = try await store.startRefetch(zone, .fresh)
  _ = try await store.saveRefetchPage(zone, records: [], userId: nil, nextToken: Data([1]))
  let missing = FakePages()
  missing.answer = { _, _ in throw CKError(.zoneNotFound) }
  let notFound = await errorCode { try await missing.refetch(store, zone).run(resume: true) }
  token = try await store.refetchToken(zone)
  check(notFound == .zoneNotFound && token == nil, "a missing zone drops the token")

  // The engine fetches the same zone while a page is on its way.
  let race = FakePages()
  race.answer = { _, _ in
    _ = try await store.ingest([note("gone", "1", zone: zone, modified: 10)], scope: .private, userId: nil)
    try await store.clearKnown(key("gone"))
    try await store.appendInbox(kind: "delete", payloadJson: deleteRow)
    _ = try await store.ingest([note("newer", "2", zone: zone, modified: 20)], scope: .private, userId: nil)
    try await store.enqueue(OutboxRow(key: key("mine"), recordType: "Note", fields: [:], times: [:], op: .delete))
    return page(
      [
        note("gone", "1", zone: zone, modified: 10), note("newer", "1", zone: zone, modified: 10),
        note("mine", "1", zone: zone, modified: 10),
      ], 1, more: false)
  }
  try await race.refetch(store, zone).run(resume: false)
  rows = try await inboxRows(store)
  let knownGone = try await store.known(key("gone"))
  let knownNewer = try await store.known(key("newer"))
  check(rows.last == "upsert newer 2" && rows.filter { $0.hasSuffix("gone") } == ["delete gone"],
    "an older page does not bring back a deleted record")
  check(knownGone == nil, "a deleted record stays unknown")
  check(!rows.contains { $0.contains("mine") }, "a record with a delete in the outbox stays deleted")
  check(knownNewer?.fields["title"] == .string("2") && !rows.contains("upsert newer 1"), "an older page does not undo a newer change")

  // A pending edit is merged in the page's transaction.
  try await store.enqueue(
    OutboxRow(key: key("edit"), recordType: "Note", fields: ["title": .string("local")], times: ["title": 9], op: .save))
  let merge = FakePages()
  merge.answer = { _, _ in page([note("edit", "server", zone: zone)], 1, more: false) }
  try await merge.refetch(store, zone).run(resume: false)
  rows = try await inboxRows(store)
  let edit = try await store.outbox(key("edit"))
  check(rows == ["upsert edit local"] && edit?.fields["title"] == .string("local"), "a newer local edit survives a page")

  _ = try await store.startRefetch(zone, .fresh)
  _ = try await store.saveRefetchPage(zone, records: [], userId: nil, nextToken: Data([1]))
  await store.destroy()
  let closed = try? await store.saveRefetchPage(zone, records: [], userId: nil, nextToken: Data([2]))
  let reopened = try Store(url: url)
  token = try await reopened.refetchToken(zone)
  check(closed == nil && token == nil, "an account change drops the token, and a late page cannot write")
  await reopened.destroy()
} catch {
  failures += 1
  print("✗ refetch threw \(error)")
}

// MARK: RefetchQueue

do {
  actor Runs {
    var active = 0
    var most = 0
    var count = 0
    func begin() { active += 1; count += 1; most = max(most, active) }
    func end() { active -= 1 }
  }
  let runs = Runs()
  let queue = RefetchQueue()
  let zone = ZoneKey(scope: .private, owner: "", zone: "notes")
  func start(resume: Bool) -> Task<Void, Error> {
    Task {
      try await queue.run(zone, resume: resume) {
        await runs.begin()
        try await Task.sleep(nanoseconds: 200_000_000)
        await runs.end()
      }
    }
  }
  var calls = [start(resume: false)]
  while await runs.count == 0 { await Task.yield() }
  calls.append(start(resume: true))
  try await Task.sleep(nanoseconds: 50_000_000)
  calls += [start(resume: false), start(resume: false)]
  for call in calls { try await call.value }
  let (most, count) = await (runs.most, runs.count)
  check(most == 1, "one zone has one refetch at a time")
  check(count == 2, "a resume joins, and waiting fresh calls share one run")
  try await start(resume: true).value
  let after = await runs.count
  check(after == 3, "a call after the end runs again")
} catch {
  failures += 1
  print("✗ refetch queue threw \(error)")
}

print("\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
