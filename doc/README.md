# Documentation

Documentation index for native_workmanager. The current version is in
[`pubspec.yaml`](../pubspec.yaml) and [CHANGELOG.md](../CHANGELOG.md).

## Getting Started

| File | Description |
|------|-------------|
| [GETTING_STARTED.md](GETTING_STARTED.md) | Quick start with copy-paste examples |
| [MIGRATION_GUIDE.md](MIGRATION_GUIDE.md) | Migrate from `workmanager` step by step |
| [MIGRATION_TOOL_README.md](MIGRATION_TOOL_README.md) | `dart run native_workmanager:migrate` analyzer |

## Platform Guides

| File | Description |
|------|-------------|
| [ANDROID_SETUP.md](ANDROID_SETUP.md) | Android minSdk 26+, ProGuard, permissions, foreground services |
| [IOS_SETUP_GUIDE.md](IOS_SETUP_GUIDE.md) | iOS setup, `Info.plist`, BGTaskScheduler identifiers |
| [IOS_BACKGROUND_LIMITS.md](IOS_BACKGROUND_LIMITS.md) | iOS 30-second rule, BGTaskScheduler, periodic limitations |

## API & Technical Reference

| File | Description |
|------|-------------|
| [API_REFERENCE.md](API_REFERENCE.md) | API documentation for all public types |
| [BEST_PRACTICES.md](BEST_PRACTICES.md) | Production checklist, reliability, what is and is not measured |
| [CONCURRENCY.md](CONCURRENCY.md) | `maxConcurrentTasks`, chains and parallel work |
| [REMOTE_TRIGGER_SIGNING.md](REMOTE_TRIGGER_SIGNING.md) | Signing FCM/APNs remote-trigger pushes (v2) |
| [SECURITY.md](SECURITY.md) | Path traversal, URL validation |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Common problems by symptom |
| [FAQ.md](FAQ.md) | Frequently asked questions |

## Use Cases

| File | Description |
|------|-------------|
| [use-cases/01-periodic-api-sync.md](use-cases/01-periodic-api-sync.md) | Periodic background sync |
| [use-cases/02-file-upload-with-retry.md](use-cases/02-file-upload-with-retry.md) | Reliable file upload with backoff |
| [use-cases/03-background-cleanup.md](use-cases/03-background-cleanup.md) | Scheduled cache/temp file cleanup |
| [use-cases/04-photo-auto-backup.md](use-cases/04-photo-auto-backup.md) | Photo library backup workflow |
| [use-cases/05-hybrid-workflow.md](use-cases/05-hybrid-workflow.md) | Mixing native workers with Dart callbacks |
| [use-cases/06-chain-processing.md](use-cases/06-chain-processing.md) | Multi-step task chains (Download → Process → Upload) |
| [use-cases/07-custom-native-workers.md](use-cases/07-custom-native-workers.md) | Writing and registering custom Kotlin/Swift workers |

## Worker Guides

| File | Description |
|------|-------------|
| [workers/CRYPTO_OPERATIONS.md](workers/CRYPTO_OPERATIONS.md) | AES-256 encryption, PBKDF2, file hashing |
| [workers/FILE_SYSTEM.md](workers/FILE_SYSTEM.md) | Copy, move, delete, list, mkdir |
| [workers/FILE_DECOMPRESSION.md](workers/FILE_DECOMPRESSION.md) | ZIP extraction with zip-slip/bomb protection |
| [workers/IMAGE_PROCESSING.md](workers/IMAGE_PROCESSING.md) | Resize, compress, format conversion |

## Integration Guides

| File | Description |
|------|-------------|
| [integrations/dio.md](integrations/dio.md) | Use Dio interceptors with native workers |
| [integrations/firebase.md](integrations/firebase.md) | Firebase + background sync |
| [integrations/hive.md](integrations/hive.md) | Hive database background operations |
| [integrations/sentry.md](integrations/sentry.md) | Error tracking for background tasks |

## Research notes

| File | Description |
|------|-------------|
| [research/ISSUE_84_CONCURRENCY.md](research/ISSUE_84_CONCURRENCY.md) | How `maxConcurrentTasks` is enforced (#84) |

## Quick Navigation

- **[../README.md](../README.md)** — Package overview and feature table
- **[../ROADMAP.md](../ROADMAP.md)** — What is planned, done and deliberately deferred
- **[../CHANGELOG.md](../CHANGELOG.md)** — Version history
- **[../CONTRIBUTING.md](../CONTRIBUTING.md)** — Contributing guidelines
- **[../example/](../example/)** — Working example app
