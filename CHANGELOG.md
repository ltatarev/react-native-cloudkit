# Changelog

## [1.2.1](https://github.com/ltatarev/react-native-cloudkit/compare/1.2.0...1.2.1) (2026-12-22)

### Bug Fixes

* clear a waiting sync status when sync works again ([7dd27d1](https://github.com/ltatarev/react-native-cloudkit/commit/7dd27d1e5e81f75b74b7753f1a90f321776e8d73))
* send the error code to JS ([3f2814c](https://github.com/ltatarev/react-native-cloudkit/commit/3f2814ced9a2d7db7d3867c8aced3d4cc088aec0))

## [1.2.0](https://github.com/ltatarev/react-native-cloudkit/compare/1.1.1...1.2.0) (2026-12-18)

### Features

* let drainInbox read one zone, or zones by name prefix ([f924073](https://github.com/ltatarev/react-native-cloudkit/commit/f9240732ff9e6955f486f02ba1a284b22c8cf108))
* resume an interrupted refetchZone and deliver pages as they arrive ([387c6f7](https://github.com/ltatarev/react-native-cloudkit/commit/387c6f7699541e77beec59fcea11713d6e4697c7))

### Bug Fixes

* keep newer edits when an older send fails ([9c065f0](https://github.com/ltatarev/react-native-cloudkit/commit/9c065f040bdb0113b9e2649dc72ba5ca28ff6e3a))

## [1.2.0-beta.0](https://github.com/ltatarev/react-native-cloudkit/compare/1.1.1...1.2.0-beta.0) (2026-12-17)

### Features

* let drainInbox read one zone, or zones by name prefix ([f924073](https://github.com/ltatarev/react-native-cloudkit/commit/f9240732ff9e6955f486f02ba1a284b22c8cf108))
* resume an interrupted refetchZone and deliver pages as they arrive ([387c6f7](https://github.com/ltatarev/react-native-cloudkit/commit/387c6f7699541e77beec59fcea11713d6e4697c7))

### Bug Fixes

* keep newer edits when an older send fails ([9c065f0](https://github.com/ltatarev/react-native-cloudkit/commit/9c065f040bdb0113b9e2649dc72ba5ca28ff6e3a))

## [1.1.1](https://github.com/ltatarev/react-native-cloudkit/compare/1.1.0...1.1.1) (2026-12-17)

### Bug Fixes

* stop losing unsent changes and the user ID ([ca56d28](https://github.com/ltatarev/react-native-cloudkit/commit/ca56d28bc48650872cd0fdd380499e304247d508))

## [1.1.0](https://github.com/ltatarev/react-native-cloudkit/compare/1.0.0...1.1.0) (2026-11-25)

### Features

* add refetchZone to deliver a zone's records again ([b7ddaa9](https://github.com/ltatarev/react-native-cloudkit/commit/b7ddaa99ae9f7c2fe37f033bbf8259d1a618460b))

## [1.0.0](https://github.com/ltatarev/react-native-cloudkit/compare/0.1.0-alpha.0...1.0.0) (2026-11-03)

## 0.1.0-alpha.0 (2026-10-07)

### Features

* add the CloudKit spec, the TS layer and the pure Swift core ([af22a22](https://github.com/ltatarev/react-native-cloudkit/commit/af22a22c268a44b1c8796ca30edf3b7b4b97d2dc))
* add the native store, private and shared sync, sharing and the example app ([ec23eaf](https://github.com/ltatarev/react-native-cloudkit/commit/ec23eaf631bf16ecac794bf5701657f6e8edd11c))

### Bug Fixes

* remove the unused try? warning in the store rollback ([7bce6de](https://github.com/ltatarev/react-native-cloudkit/commit/7bce6de77618f3727e2c28f3a9f8ff92fe862379))
