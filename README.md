# @ltatarev/react-native-cloudkit

[![npm](https://img.shields.io/npm/v/@ltatarev/react-native-cloudkit)](https://www.npmjs.com/package/@ltatarev/react-native-cloudkit)
[![CI](https://github.com/ltatarev/react-native-cloudkit/actions/workflows/ci.yml/badge.svg)](https://github.com/ltatarev/react-native-cloudkit/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](./LICENSE)
![Platform: iOS 17+](https://img.shields.io/badge/platform-iOS%2017%2B-lightgrey.svg)

CloudKit sync and zone-wide sharing for bare React Native apps, built on
`CKSyncEngine`. The package never learns what your data is. Your app's own
database stays the source of truth. The package only moves changes in and
out of iCloud.

- **Offline first.** Writes go to a native outbox and return at once.
- **A durable inbox.** Inbound changes wait until your app acks them, so a
  crash never loses a change.
- **Field-level merge.** Two devices that edit different fields of one
  record both keep their edits.
- **Zone-wide sharing.** One `CKShare` per zone, with your own join screen.
- **Small.** One dependency: `react-native-nitro-modules`. Native code uses
  the system `sqlite3`, CloudKit, UIKit and Network only.

## Contents

- [Requirements](#requirements)
- [Install](#install)
- [Bare app setup](#bare-app-setup)
- [Configure](#configure)
- [Write, then read the inbox](#write-then-read-the-inbox)
- [Sharing](#sharing)
- [Sync status](#sync-status)
- [React hooks](#react-hooks)
- [Errors](#errors)
- [API reference](#api-reference)
- [Before release: deploy the schema](#before-release-deploy-the-schema)
- [Status](#status)
- [Develop](#develop)

## Requirements

| | Version |
| --- | --- |
| iOS | 17.0 or later |
| React Native | Tested with 0.86 and 0.88 |
| `react-native-nitro-modules` | 0.35.9 or later |
| Xcode | Tested with 26 |
| Android | Builds, but does nothing: every call resolves with an empty or "not available" answer, and `isAvailable()` is `false`. |
| Expo | Bare workflow or prebuild only. There is no config plugin, so do the setup below by hand. |

## Install

```sh
yarn add @ltatarev/react-native-cloudkit react-native-nitro-modules
cd ios && pod install
```

## Bare app setup

1. In the Apple Developer portal, create an iCloud container
   (`iCloud.com.example.app`). Enable iCloud (CloudKit) and Push
   Notifications on the app's bundle id.
2. Raise the iOS target to 17: `platform :ios, '17.0'` in the `Podfile`, and
   `IPHONEOS_DEPLOYMENT_TARGET = 17.0` on the app target.
3. Add an entitlements file, and set `CODE_SIGN_ENTITLEMENTS` to it:

   ```xml
   <key>aps-environment</key>
   <string>development</string>
   <key>com.apple.developer.icloud-container-identifiers</key>
   <array><string>iCloud.com.example.app</string></array>
   <key>com.apple.developer.icloud-services</key>
   <array><string>CloudKit</string></array>
   ```

4. In `Info.plist`, add `CKSharingSupported` (`true`) and the background
   mode:

   ```xml
   <key>CKSharingSupported</key>
   <true/>
   <key>UIBackgroundModes</key>
   <array><string>remote-notification</string></array>
   ```

5. In the AppDelegate, add one method, so a tapped share link reaches the
   package. The app target cannot import the package module (it needs C++
   interop), so the method posts one notification:

   ```swift
   import CloudKit

   func application(
     _ application: UIApplication,
     userDidAcceptCloudKitShareWith metadata: CKShare.Metadata
   ) {
     NotificationCenter.default.post(
       name: Notification.Name("RNCKUserDidAcceptCloudKitShare"), object: metadata)
   }
   ```

   This works for an app without a scene manifest. An app with one gets the
   metadata in the scene delegate, at two points. Post the same
   notification at both:

   ```swift
   // The app is running.
   func windowScene(
     _ windowScene: UIWindowScene,
     userDidAcceptCloudKitShareWith metadata: CKShare.Metadata
   ) {
     NotificationCenter.default.post(
       name: Notification.Name("RNCKUserDidAcceptCloudKitShare"), object: metadata)
   }

   // The invite starts the app. Add this to scene(_:willConnectTo:options:).
   if let metadata = connectionOptions.cloudKitShareMetadata {
     NotificationCenter.default.post(
       name: Notification.Name("RNCKUserDidAcceptCloudKitShare"), object: metadata)
   }
   ```

6. Build and run on a device signed in to iCloud. `getAccountStatus()`
   resolves `available`.

## Configure

Call `configure` once at launch, before any other call.

```ts
import { configure } from '@ltatarev/react-native-cloudkit';

await configure({
  containerId: 'iCloud.com.example.app',
  recordTypes: {
    Note: {
      fields: { title: 'string', body: 'string', pinnedAt: 'date' },
      conflict: 'fieldMerge', // the default
    },
  },
});
```

Field types: `string`, `int`, `double`, `bool`, `date`, `stringList`. A
record type and a field start with a letter. The prefix `RNCK_` is
reserved: the package writes `RNCK_fieldTimes` on every record.

Names: a zone or record name is ASCII, 255 characters or fewer, and does not
start with `_`. A user id starts with `_`, so put it after a prefix
(`take-<userId>-…`).

## Write, then read the inbox

Writes go to a native outbox and return at once, online or offline. The
engine sends them when it can.

```ts
await saveRecords([
  { zone: { scope: 'private', name: 'notes' }, recordName: 'note-1',
    recordType: 'Note', fields: { title: 'Hi', body: '' } },
]);
```

Inbound changes wait in a durable inbox until you ack them. Apply them to
your database first, then ack:

```ts
addListener('inboxChanged', async () => {
  const events = await drainInbox();
  await applyToMyDatabase(events); // one transaction
  await ackInbox(events.map((event) => event.id));
});
```

Drain once at launch too: a push can fetch while JS is not running.

When different parts of the app handle different zones, let each one read
only its own. Otherwise a page full of one part's events hides the other's:

```ts
await drainInbox({ zone: { scope: 'private', name: 'library' } });
await drainInbox({ zone: { namePrefix: 'list-' }, limit: 50 });
```

A prefix matches private and shared zones. Events of a zone that nobody
drains stay in the inbox.

Event kinds: `upsert` (with `createdBy`, `modifiedBy`, `createdAt`,
`modifiedAt`), `delete`, `zoneDeleted`, `conflictResolved`, and
`writeFailed` (for example a read-only participant's write). A refused write
stays in the outbox and is tried again at each launch, so `writeFailed` can
come more than once for one record.

### Refetch a zone

`refetchZone(zone)` delivers every record of a zone again. Use it after the
app emptied its own copy. Records arrive in pages, with `inboxChanged` after
each page that has records, and the promise resolves after the last one.

A large zone takes many pages, and iOS can suspend or kill the app between
them. Each page is saved together with its place in the zone, so
`{ resume: true }` continues after the last saved page:

```ts
// 1. Empty the local copy and save refetchState = 'fresh', in one
//    transaction. Then start at the first page.
await refetchZone(zone);
// 2. In the transaction that applies the first events of this refetch, save
//    refetchState = 'resume'. Ack after it.
// 3. When the promise resolves, clear refetchState.

// At launch, or after a rejected call:
if (refetchState) {
  await refetchZone(zone, { resume: refetchState === 'resume' });
}
```

- The default starts at the first page and removes the zone's inbox rows.
  Use it each time the app empties its copy. A resume would skip the pages
  that the app applied before that.
- A resume keeps the inbox rows that are not acked. With nothing to
  continue, or when iCloud no longer accepts the saved place, it starts at
  the first page. The app then gets some records again.
- A finished refetch, `deleteZone`, a zone deleted event and an account
  change all remove the saved place.
- One zone has one refetch at a time. A call with `resume` joins the one
  that runs. A call without it waits for that one to end, then starts again.
- Normal sync goes on during a refetch. A page that is older than a change
  or a delete from normal sync does not undo it.

### Conflicts

The policy is per record type:

- `fieldMerge` (default): each field keeps the newer edit, by the
  per-field time in `RNCK_fieldTimes`. A tie goes to the server.
- `serverWins`: the server's record wins.
- `clientWins`: this device's fields win.

The app gets `conflictResolved`, and an `upsert` with the result when the
record is not what the app holds. **Clock skew:** `fieldMerge` trusts the
device clocks. A device with a wrong clock can make an older edit win. This
is accepted, because most records have one writer.

### Zone deleted: the app's obligations

| Reason | Cause | The package | The app |
| --- | --- | --- | --- |
| `deleted` | Another device of the same reader deleted the zone. | Clears the zone's rows. | Deletes the zone's local data. |
| `purged` | The reader deleted the app's iCloud data in Settings. | Clears the zone's rows and marks the zone "do not sync". `saveRecords` into it fails with `zoneNotSyncing` until `ensureZone`. | Keeps local data. Does not upload it again. |
| `encryptedDataReset` | The reader reset the account's encryption keys. | Creates the zone again, clears its system fields and outbox. | Keeps local data and saves every record of the zone again. This is the only "send everything" signal. |
| `shareEnded` | The owner stopped sharing, or removed this participant. | Clears the zone's rows. | Offers "Keep a copy". |

### Account changed: the app's obligations

| Kind | The package | The app |
| --- | --- | --- |
| `signIn` | Keeps the outbox, so edits made while signed out are sent. | Saves again every local record it wants in iCloud. |
| `signOut` | Deletes the whole store, outbox included. | Decides about its local data. |
| `switchAccounts` | Deletes the whole store, outbox included. | Decides whether to upload its local data into the new account. The package never does this by itself. |

The data of one Apple ID never reaches another Apple ID inside the package.

## Sharing

One shared zone is one `CKShare(recordZoneID:)`. New records in the zone
are shared automatically.

```ts
await presentShareSheet({ scope: 'private', name: 'list-1' }, {
  title: 'Halloween 2026', permission: 'readWrite',
}); // 'shared' | 'cancelled'

const share = await getShare({ scope: 'private', name: 'list-1' });
await setParticipantPermission(zone, participantId, 'readOnly'); // owner
await removeParticipant(zone, participantId);                    // owner
await stopSharing(zone);                                         // owner
await leaveShare({ scope: 'shared', name: 'list-1', owner });    // participant
await presentManageSheet(zone); // UICloudSharingController
```

The package never accepts an invite by itself. A tapped link emits
`inviteReceived` with a token, the title, the owner's name and the
participant count. Show your own join screen, then call
`acceptInvite(token)`, which resolves the joined zone and emits
`shareAccepted`. An invite that arrives before `configure` is emitted after
it. A share URL that reaches the app through `Linking` goes to
`acceptShareUrl(url)`, which emits the same `inviteReceived`.

A participant's name is `null` when the person is not discoverable.

## Sync status

`addListener('syncStatus', …)`, or `useSyncStatus()`:

- `idle` with `lastSyncedAt`
- `syncing`
- `waiting` with a reason: `offline`, `quotaExceeded`, `noAccount`,
  `throttled` (with `retryAfter` seconds), or `other`

A waiting state never rejects a write. The write waits in the outbox.

A waiting state ends when the same kind of sync works again. `quotaExceeded`
ends after a send without an error, not after a fetch, because a fetch still
works while the storage is full.

States that are hard to trigger on purpose:

- `quotaExceeded` needs an account with full iCloud storage. Untested until
  such an account exists.
- `throttled` comes from `requestRateLimited` or `zoneBusy`, which CloudKit
  sends under load only. It is covered by the Swift unit tests of the error
  map, not on a device.
- `other` for `participantMayNeedVerification` needs a participant whose
  Apple ID CloudKit asks to verify. Covered by the unit tests only.

## React hooks

```ts
import { useAccountStatus, useShare, useSyncStatus } from
  '@ltatarev/react-native-cloudkit/react';
```

Thin wrappers over `addListener`. `useAccountStatus` reads again when the
account changes and when the app comes to the foreground.

## Errors

A refused call rejects with `CloudKitError` and a `code`: `notConfigured`,
`invalidName`, `invalidField`, `unknownRecordType`, `recordTooLarge` (over
1 MB), `zoneNotSyncing`, `notOwner`, `shareNotFound`, `inviteNotFound`,
`cloudKit`, `unknown`. The network being down is never an error.

The package never logs record contents. Logs have record names, zone names
and error codes.

## API reference

All functions come from `@ltatarev/react-native-cloudkit`. The hooks come
from `@ltatarev/react-native-cloudkit/react`.

| Function | Result | Use |
| --- | --- | --- |
| `configure(options)` | `Promise<void>` | Set the container and the record types. Call it once, first. |
| `isAvailable()` | `boolean` | `true` on iOS 17 or later. |
| `getAccountStatus()` | `Promise<AccountStatus>` | The iCloud account state. |
| `getCurrentUserId()` | `Promise<string \| null>` | The user record name of the signed-in account. When iCloud cannot answer (offline, busy), the last one this device saw. `null` when signed out, or when no ID is known yet. |
| `ensureZone(zone)` | `Promise<void>` | Create a private zone, or turn on a purged zone again. |
| `deleteZone(zone)` | `Promise<void>` | Delete a zone and its records. |
| `listZones(scope)` | `Promise<ZoneInfo[]>` | The known zones of one database. |
| `saveRecords(records)` | `Promise<void>` | Put changes in the outbox. |
| `deleteRecords(refs)` | `Promise<void>` | Put deletes in the outbox. |
| `syncNow()` | `Promise<void>` | Send and fetch now. |
| `drainInbox(options?)` | `Promise<InboxEvent[]>` | Read the oldest inbound changes that are not acked. `options` is a limit (default 200), or `{ limit, zone }`, where `zone` is a zone or `{ namePrefix }`. |
| `ackInbox(ids)` | `Promise<void>` | Remove applied events from the inbox. |
| `refetchZone(zone, options?)` | `Promise<void>` | Deliver every record of a zone again, as `upsert` events. Use it after the app emptied its own copy. Deletes are not delivered again. `{ resume: true }` continues one that was interrupted. See [Refetch a zone](#refetch-a-zone). |
| `presentShareSheet(zone, options)` | `Promise<'shared' \| 'cancelled'>` | Share a private zone. |
| `presentManageSheet(zone)` | `Promise<void>` | Show `UICloudSharingController` for a shared zone. |
| `getShare(zone)` | `Promise<ShareInfo \| null>` | The share and its participants. |
| `setParticipantPermission(zone, id, permission)` | `Promise<void>` | Owner only. |
| `removeParticipant(zone, id)` | `Promise<void>` | Owner only. |
| `stopSharing(zone)` | `Promise<void>` | Owner only. Deletes the share. The zone and its records stay. |
| `leaveShare(zone)` | `Promise<void>` | Participant only. |
| `acceptInvite(token)` | `Promise<ZoneInfo>` | Join after `inviteReceived`. |
| `acceptShareUrl(url)` | `Promise<void>` | Read a share URL from `Linking`. It emits `inviteReceived`. |
| `addListener(event, listener)` | `() => void` | Subscribe. Call the result to unsubscribe. |

| Event | Payload |
| --- | --- |
| `inboxChanged` | none |
| `syncStatus` | `SyncStatus` |
| `accountChanged` | `AccountChange` |
| `inviteReceived` | `Invite` |
| `shareAccepted` | `ZoneInfo` |

Every type is exported. The TSDoc comments in
[`src/types.ts`](./src/types.ts) give the details.

## Before release: deploy the schema

CloudKit creates record types in the development environment only. Before
you ship, deploy the schema to production in CloudKit Console. After a
production deploy, a record type or a field cannot be deleted, so every
field name is permanent.

## Status

Private sync and sharing are tested on two physical iPhones, and in a
production app on TestFlight. The full checklist is in
[`example/TESTING.md`](./example/TESTING.md).

These are not tested on devices yet:

- Sign out of iCloud and sign in again with no relaunch.
- A kill of the app during a sync, or during a refetch and then a resume.
- `purged`, after Delete Data in the iCloud storage settings.
- `quotaExceeded`, with full iCloud storage.
- A switch of Apple IDs on one device.
- An Android build. It must resolve `isAvailable()` as `false`.

On a Debug build, iOS can hold the CloudKit push for minutes, so a change
from another device arrives late. A TestFlight or App Store build gets the
push in seconds. Test sync timing on a TestFlight build.

The Swift unit tests cover the error map, the conflict merge, the field
codec, the validation, the store and the refetch paging. Report a problem in
[GitHub issues](https://github.com/ltatarev/react-native-cloudkit/issues).

## Develop

```sh
yarn typecheck && yarn lint && yarn test && yarn test:swift
yarn example ios
```

`yarn test:swift` compiles the pure Swift in `ios/Core`, the store and the
refetch paging for macOS, and runs their tests. The example app uses its own container,
`iCloud.com.ltatarev.cloudkit-example`, on the bundle id
`com.ltatarev.cloudkit-example`. See [`example/README.md`](./example/README.md)
to run it, and [`CONTRIBUTING.md`](./CONTRIBUTING.md) to send a change.

## License

[MIT](./LICENSE) © Lucija Tatarević
