# Create a Companion watchOS App

Add an embedded Apple Watch app to your iOS app.

## Overview

With xtool, you can build, sign, and deploy a companion watchOS app embedded inside your iOS app bundle (`Watch/<Product>.app`) directly from Linux or macOS.

> Note: This guide assumes you already have an xtool-based iOS application up and running. If you don't, create one first with <doc:First-app>. On Linux, make sure your Darwin SDK includes the WatchOS SDK (run `xtool sdk update` if your SDK was installed before watchOS support was added).

## Step 1: Add a watchOS product

Declare a second library product and target in your `Package.swift`, along with a `.watchOS(...)` deployment target.

```diff
  // swift-tools-version: 6.0

  import PackageDescription

  let package = Package(
      name: "Hello",
-     platforms: [.iOS(.v17)],
+     platforms: [.iOS(.v17), .watchOS(.v10)],
      products: [
          .library(
              name: "Hello",
              targets: ["Hello"]
          ),
+         .library(
+             name: "HelloWatch",
+             targets: ["HelloWatch"]
+         ),
      ],
      targets: [
          .target(name: "Hello"),
+         .target(name: "HelloWatch"),
      ]
  )
```

## Step 2: Configure `watchApp` in `xtool.yml`

Add a `watchApp` section to your `xtool.yml` specifying the watchOS library product and any optional metadata:

```yaml
version: 1
bundleID: com.example.Hello
product: Hello
watchApp:
  product: HelloWatch
  # Optional fields:
  # bundleID: com.example.Hello.watchkitapp
  # infoPath: WatchApp/Info.plist
  # iconPath: Resources/AppIcon.png
  # entitlementsPath: WatchApp/HelloWatch.entitlements
  # resources:
  #   - Shared/Resources/config.json
  # architectures:
  #   - arm64
  #   - arm64_32
```

By default, xtool builds a universal watchOS binary (`arm64` + `arm64_32`) for device builds so it runs on both newer 64-bit Apple Watches (Series 9 / Ultra 2 and newer) and earlier 32-bit-pointer Apple Watches. If you only target a specific Watch model, you can narrow `architectures` (for example, `[arm64]`) for faster builds.

xtool automatically sets `WKApplication`, `WKRunsIndependentlyOfCompanionApp`, `UIDeviceFamily = [4]`, and `WKCompanionAppBundleIdentifier` in the watch app's `Info.plist`, and keeps `WKCompanionAppBundleIdentifier` in sync with your provisioned iOS bundle ID during signing.

## Step 3: Write your watchOS app

Create `Sources/HelloWatch/HelloWatchApp.swift`:

```swift
import SwiftUI

@main
struct HelloWatchApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Hello from Apple Watch!")
        }
    }
}
```

## Step 4: Register your Apple Watch and deploy

Connect your iPhone (with your Apple Watch paired and Developer Mode enabled on both devices), then discover and register your Watch's UDID with Apple Developer Services:

```bash
xtool ds devices watch --register
```

Finally, build, sign, and deploy both the iOS companion app and embedded watchOS app:

```bash
xtool dev run
```

After installing the iOS app on your iPhone, xtool automatically connects to your paired Apple Watch over `companion_proxy` and streams the signed watchOS app via `streaming_zip_conduit`. On the first Watch deployment from a new host, tap **Trust** on your Apple Watch when prompted.

To install only the iOS app without deploying to the paired Apple Watch, pass `--skip-watch`:

```bash
xtool dev run --skip-watch
```
