<div align="center">

# native_workmanager_gen

**Compile-time `@WorkerCallback` registry & type-safe callback ID generator for [`native_workmanager`](https://pub.dev/packages/native_workmanager)**

[![pub.dev](https://img.shields.io/pub/v/native_workmanager_gen?style=flat-square&color=02569B&label=pub.dev)](https://pub.dev/packages/native_workmanager_gen)
[![pub points](https://img.shields.io/pub/points/native_workmanager_gen?style=flat-square&color=0D9488&label=pub%20points)](https://pub.dev/packages/native_workmanager_gen/score)
[![CI](https://img.shields.io/github/actions/workflow/status/brewkits/native_workmanager/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/brewkits/native_workmanager/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](https://opensource.org/licenses/MIT)

</div>

---

Code generator for [native_workmanager](https://pub.dev/packages/native_workmanager).

Generates type-safe Dart callback IDs and a worker registry from `@WorkerCallback` annotations, eliminating manual string registration and enabling compile-time validation.

## Installation

```yaml
dev_dependencies:
  native_workmanager_gen: ^1.12.1
  build_runner: ^2.4.0
```

## Usage

Annotate your top-level background callback functions:

```dart
import 'package:native_workmanager/native_workmanager.dart';

@WorkerCallback('uploadSync')
Future<bool> uploadSyncCallback(String? inputData) async {
  // background work
  return true;
}
```

Run the code generator:

```sh
dart run build_runner build
```

This generates a `workers.g.dart` file with type-safe callback IDs.

## Additional information

- [native_workmanager on pub.dev](https://pub.dev/packages/native_workmanager)
- [Source code](https://github.com/brewkits/native_workmanager/tree/main/native_workmanager_gen)
- [Issue tracker](https://github.com/brewkits/native_workmanager/issues)

---

<div align="center">

**[BrewKits](https://brewkits.dev)** &nbsp;·&nbsp; [`native_workmanager`](https://github.com/brewkits/native_workmanager) &nbsp;·&nbsp; [pub.dev](https://pub.dev/packages/native_workmanager_gen) &nbsp;·&nbsp; [Issues](https://github.com/brewkits/native_workmanager/issues)

</div>
