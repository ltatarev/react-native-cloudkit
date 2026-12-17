import CloudKit
import Foundation

// Pure Swift tests for `ios/Core`. Run with `yarn test:swift`. The files are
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

print("\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
