#
# Native WorkManager for Flutter - iOS
# Uses KMP WorkManager as the native engine
#
Pod::Spec.new do |s|
  s.name             = 'native_workmanager'
  s.version          = '1.11.1'
  s.summary          = 'Background task manager for Flutter using platform-native APIs.'
  s.description      = <<-DESC
Native WorkManager is a Flutter plugin that provides native background task scheduling
using Kotlin Multiplatform. It runs tasks without waking up the Flutter Engine,
saving battery and memory.

Features:
- Zero Flutter Engine overhead for native workers
- Task chains (A → B → C workflows)
- Auto iOS configuration (reads Info.plist)
- Built-in HTTP workers (request, upload, download, sync)
                       DESC
  s.homepage         = 'https://github.com/brewkits/native_workmanager'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'Brewkits' => 'vietnguyentuan@gmail.com' }
  s.source           = { :path => '.' }
  # Sources now live in the SPM-compatible location (shared with Package.swift).
  # native_workmanager_objc holds the +load BGTask registrar (Issue #36) — in the
  # CocoaPods build it compiles into the same mixed-language pod target, so the
  # Swift side sees NWMBGTaskRegistrar through the umbrella header (no import).
  s.source_files     = 'native_workmanager/Sources/native_workmanager/**/*.{swift,h,m}',
                       'native_workmanager/Sources/native_workmanager_objc/**/*.{h,m}'
  s.frameworks       = 'BackgroundTasks'
  s.dependency 'Flutter'
  s.platform         = :ios, '14.0'

  # Ensure Swift files are included
  s.ios.deployment_target = '14.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386'
  }
  s.swift_version = '5.0'

  # KMP WorkManager Framework (kmpworkmanager v3.5.0 for now; 3.5.2 once its zip exists)
  # Downloaded from GitHub Releases to stay under the pub.dev 100 MB package limit.
  # RELEASE STEP (needs a Mac): build KMPWorkManager.xcframework.zip from the kmpworkmanager
  # v3.5.2 TAG, copy the framework to ios/Frameworks/ (git-tracked, for local/CI builds),
  # attach the zip to the v1.12.0 release and point this URL at it. This download only
  # fires for pub.dev installs where .pubignore strips ios/Frameworks/. Keep this URL and
  # Package.swift's binaryTarget URL on the same asset.
  s.prepare_command = <<-CMD
    set -e
    if [ ! -d "Frameworks/KMPWorkManager.xcframework" ]; then
      echo "Downloading KMPWorkManager.xcframework v3.5.0..."
      mkdir -p Frameworks
      curl -L --retry 3 -o /tmp/KMPWorkManager.xcframework.zip \
        "https://github.com/brewkits/native_workmanager/releases/download/v1.8.0/KMPWorkManager.xcframework.zip"
      rm -rf /tmp/kmpwm_extract
      unzip -o /tmp/KMPWorkManager.xcframework.zip -d /tmp/kmpwm_extract
      # Release zip may be flat or wrapped in a Frameworks/ dir - handle both.
      SRC=$(find /tmp/kmpwm_extract -maxdepth 2 -type d -name 'KMPWorkManager.xcframework' | head -1)
      rm -rf Frameworks/KMPWorkManager.xcframework
      mv "$SRC" Frameworks/KMPWorkManager.xcframework
      rm -rf /tmp/KMPWorkManager.xcframework.zip /tmp/kmpwm_extract
    fi
  CMD
  s.vendored_frameworks = 'Frameworks/KMPWorkManager.xcframework'

  # Privacy manifest for background task APIs (iOS 17+ App Store requirement)
  s.resource_bundles = {'native_workmanager_privacy' => ['native_workmanager/Sources/native_workmanager/PrivacyInfo.xcprivacy']}
end
