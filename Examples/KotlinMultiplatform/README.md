# Kotlin Multiplatform with xtool

This SwiftUI app calls a Kotlin counter through a local SwiftPM binary target.
The counter lives in `commonMain` and gets its platform label from `iosMain`.

Run the commands below from `Examples/KotlinMultiplatform`.

## Build the shared framework

Use macOS with Xcode, a JDK and Gradle on your PATH. The example was tested
with Gradle 8.10.2. The [Kotlin Gradle plugin](https://kotlinlang.org/docs/multiplatform/multiplatform-build-native-binaries.html#build-xcframeworks)
builds one static framework for iOS devices and another for Apple silicon
simulators, then combines them into an XCFramework.

```sh
gradle -p Kotlin :shared:assembleSharedReleaseXCFramework
mkdir -p Frameworks
cp -R Kotlin/shared/build/XCFrameworks/release/Shared.xcframework Frameworks/
```

Run these steps again after editing Kotlin code. If you build the app on a
different host, transfer the whole `Frameworks/Shared.xcframework` directory
to the same relative path there. SwiftPM needs it before it can resolve the
package. xtool does not invoke Gradle.

## Build the app

With xtool 2.x and its iOS build prerequisites set up, choose a destination.

```sh
# iOS device
xtool dev build --ipa

# Apple silicon simulator
xtool dev build --triple arm64-apple-ios-simulator
```

To check the Kotlin calls on macOS, build for the simulator last, then run
the app on a booted arm64 iOS 17 or later simulator.

```sh
xcrun simctl install booted xtool/KotlinCounter.app
xcrun simctl launch booted sh.xtool.examples.KotlinCounter
```

Tap the button twice. Its label should change from “Tap to count” to
“Kotlin on iOS · 1” and then “Kotlin on iOS · 2”.

## Rendering UI in Kotlin

The separate [Compose example](Compose/) embeds a Compose Multiplatform view
controller in SwiftUI. It can be built independently of the counter.
