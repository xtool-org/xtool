# Hosting Compose Multiplatform in SwiftUI

This standalone variant displays a Kotlin `BasicText` composable instead of
a SwiftUI counter. Kotlin exports `homeController()` as `HomeKt.homeController()`.
SwiftUI presents the returned view controller with `UIViewControllerRepresentable`.

Follow the [counter prerequisites](../README.md#build-the-shared-framework),
then run these commands from `Examples/KotlinMultiplatform/Compose` on macOS.
The debug build includes the rendering libraries and can take a few minutes.

```sh
gradle -p Kotlin :shared:assembleComposeProbeDebugXCFramework
mkdir -p Frameworks
cp -R Kotlin/shared/build/XCFrameworks/debug/ComposeProbe.xcframework Frameworks/
```

As with the counter, you can transfer the whole `Frameworks` directory to
another configured xtool host. Choose the appropriate build command.

```sh
# iOS device
xtool dev build --ipa

# Apple silicon simulator
xtool dev build --triple arm64-apple-ios-simulator
```

After the simulator build, use a booted arm64 simulator running iOS 18.5
or later on macOS. The screen should display “Hello from Kotlin”.

```sh
xcrun simctl install booted xtool/ComposeDemo.app
xcrun simctl launch booted sh.xtool.examples.ComposeDemo
```

Two details matter when adapting this example.

- `xtool.yml` uses `infoPath` to merge `CADisableMinimumFrameDurationOnPhone`
  into the app's Info.plist. Without this key, Compose's startup check can
  fail even when the app builds successfully.
- The Swift target links the native dependencies of the static framework.
  The deployment target matches the iOS 18.5 rendering objects in the tested
  build. This example uses inline text and does not package external resources.
