# BackroadStatus SDK

A mobile SDK for integrating with [backroadstatus.com](https://backroadstatus.com) a crowdsourced road-conditions service for backroads around BC, Alberta and The Yukon. The SDK handles OAuth, condition bulletins, road geometry, offline caching, and ships a drop-in views so that your users can file a report in a few taps without you building the form.

## iOS

|||
|--- |---|
|<img src="images/demo1.png" width="400"/>|<img src="images/demo2.png" width="400"/>|
|<img src="images/demo3.png" width="400"/>|<img src="images/demo4.png" width="400"/>|



The SDK is published as one Swift package with several library products. Add only the ones you need.

| Product | What it is                                                                                                                                                                     | Depends on |
| --- |--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------| --- |
| `BackroadStatusCore` | OAuth (PKCE via AppAuth-iOS), bulletin / road API client, geometry cache, submission queue.                                                                                    | — |
| `BackroadStatusMapKit` | Vendor-neutral `MapProvider` protocol, coordinate / bounding-box types, canonical layer IDs.                                                                                   | Core |
| `BackroadStatusComposerUI` | Drop-in SwiftUI composer (`BackroadStatusReportView`) and pending-bulletins list (`BackroadStatusPendingBulletinsView`). Speaks only to `MapProvider` and is map-SDK agnostic. | Core, MapKit |
| `BackroadStatusMapLibreUI` | `MapProvider` adapter over MapLibre Native's `MLNMapView` + convenience helpers.                                                                                               | ComposerUI, MapLibre |
| `BackroadStatusMapboxUI` | `MapProvider` adapter over Mapbox Maps SDK v11's `MapView`.                                                                                                                    | ComposerUI, MapboxMaps |

Pick **one** map-SDK adapter (`MapLibreUI` or `MapboxUI`) based on what the rest of your app already uses. The composer doesn't care which.

### Requirements

- iOS 16+
- Swift 5.9 / Xcode 15+
- A registered OAuth client on backroadstatus.com (see [Server setup](#server-setup))
- One of: MapLibre Native 7+, or Mapbox Maps SDK iOS 11+ (with an access token)

### Location permission

The composer shows the device's current location on the preview map so users can see where they are while writing a report. Add the following key to your app target's **Info.plist**:

- `NSLocationWhenInUseUsageDescription` (Privacy — Location When In Use Usage Description) — a short sentence shown in the permission prompt, e.g. *"Shows your location on the map so you can see where you are while writing a road report."*

The composer never tracks location to disk or in the background, so `NSLocationAlwaysAndWhenInUseUsageDescription` is not required. If the user declines or the key is absent, the composer still works — the puck is simply not shown.

### Camera permission (optional)

When a user taps **Add photos**, the composer offers "Choose from Library" by default. To additionally let them capture a new photo without leaving the app, add the following key to your app target's **Info.plist**:

- `NSCameraUsageDescription` (Privacy — Camera Usage Description) — a short sentence shown in the permission prompt, e.g. *"Attach a photo of the road condition to your report."*

With that key present, **Add photos** becomes a menu with both **Take Photo** and **Choose from Library**. If the key is absent (or the device has no camera), the button falls back to library-only — no code change needed in your integration.

### Install (Swift Package Manager)

In Xcode: **File → Add Package Dependencies…** and paste:

```
https://github.com/francisbaileyh/BackroadStatus-SDK.git
```

Pick the products you need. A typical MapLibre-based integration takes:

- `BackroadStatusCore`
- `BackroadStatusMapKit`
- `BackroadStatusComposerUI`
- `BackroadStatusMapLibreUI`

For a Mapbox-based integration, swap `BackroadStatusMapLibreUI` for `BackroadStatusMapboxUI`.

## Server setup

Before the SDK will do anything, register an OAuth application:

1. See: [our developer docs](https://backroadstatus.com/developer/docs/rest-api.html) for more details.

Then register the redirect URI's scheme as a URL type in your app target: **Target → Info → URL Types → +**, with URL Scheme set to the scheme portion of your redirect URI.

## Configure the SDK

```swift
import SwiftUI
import BackroadStatusCore

@main
struct YourApp: App {
    init() {
        BackroadStatus.configure(
            clientId: "<your-client-id>",
            redirectUri: URL(string: "com.yourcompany.yourapp://oauth/callback")!,
            issuer: URL(string: "https://backroadstatus.com")!
        )
    }

    var body: some Scene { WindowGroup { ContentView() } }
}
```

## Sign in

The composer gates itself and it will prompt for sign-in to backroadstatus.com when the user first tries to submit a report. For most integrations you don't need an explicit sign-in button. But, if you do want one:

```swift
import BackroadStatusCore

Button("Sign in") {
    Task {
        try? await BackroadStatus.shared.signIn(presenting: rootViewController())
        let me = try? await BackroadStatus.shared.me()
        print("Signed in as \(me?.email ?? "?")")
    }
}

Button("Sign out") {
    BackroadStatus.shared.signOut()
}
```

Tokens are persisted in the Keychain (`kSecAttrAccessibleAfterFirstUnlock`) and refreshed automatically on 401.

## Present the report composer

The composer takes a road ID, a map style URL, and a view-builder that returns your map-SDK adapter. The adapter wires its native map view up to the composer via the `MapProvider` protocol.

### MapLibre

```swift
import SwiftUI
import BackroadStatusCore
import BackroadStatusComposerUI
import BackroadStatusMapLibreUI

struct YourMapScreen: View {
    @State private var composingFor: TappedRoad?

    var body: some View {
        // ... your main map view that sets `composingFor` on road tap ...
        .sheet(item: $composingFor) { road in
            BackroadStatusReportView(
                roadId: road.id,
                mapStyleURL: yourStyleURL
            ) { binding in
                MapLibreComposerMap(binding: binding)
            }
        }
    }
}
```

### Mapbox

The Mapbox adapter assumes you've configured the Mapbox access token before any `MapView` is created. Do it in your app via `init()`:

```swift
import MapboxMaps

@main
struct YourApp: App {
    init() {
        MapboxOptions.accessToken = "<your-mapbox-public-token>"
        BackroadStatus.configure(/* ... */)
    }
    // ...
}
```

Then present the composer:

```swift
import SwiftUI
import BackroadStatusCore
import BackroadStatusComposerUI
import BackroadStatusMapboxUI

.sheet(item: $composingFor) { road in
    BackroadStatusReportView(
        roadId: road.id,
        mapStyleURL: yourStyleURL
    ) { binding in
        MapboxComposerMap(binding: binding)
    }
}
```

That's it. The composer handles sign-in prompting, road geometry fetch (with offline-cache fallback), condition sliders, add-feature picker, photos, vehicle categories, submit, and offline queuing.

### Show the pending-bulletins list

Bulletins submitted offline sit in a local queue and retry automatically. `BackroadStatusPendingBulletinsView` surfaces that queue so the user can edit, retry, or discard any entry. It takes the same `map:` builder pattern because Edit re-opens the composer with the saved draft.

```swift
import BackroadStatusComposerUI
import BackroadStatusMapLibreUI // or BackroadStatusMapboxUI

NavigationLink("Pending bulletins") {
    BackroadStatusPendingBulletinsView(mapStyleURL: yourStyleURL) { binding in
        MapLibreComposerMap(binding: binding)
        // or: MapboxComposerMap(binding: binding)
    }
}
```

### Required style layers

The composer and the condition-color helper look for these layer IDs in whatever style you pass as `mapStyleURL`. The simplest starting point is to use the reference style the BackroadStatus tile server emits and layer it under your base map:

| Layer ID | Purpose |
| --- | --- |
| `roads-NOMINAL` | Line layer, roads rated nominal. |
| `roads-DEGRADED` | Line layer, roads rated degraded. |
| `roads-HEAVILY_DEGRADED` | Line layer, heavily degraded. |
| `roads-IMPASSABLE` | Line layer, impassable. |
| `roads-fallback` | Line layer, roads without a known condition. |
| `road-features-circles` | Circle layer for feature POIs (gates, washouts, bridges…). |
| `road-features-icons` | Symbol layer for the same POIs, iconified. |

The source serving these layers is `backroadstatus-roads` (source-layer `roads`).

### Align your main map's palette with the composer

Call this when your main map's style finishes loading so your map and the composer render roads with the same canonical colors regardless of what palette your style ships with:

```swift
// MapLibre
import BackroadStatusMapKit
import BackroadStatusMapLibreUI

func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
    BackroadStatusMapLayers.applyCanonicalConditionColors(style: style)
}

// Mapbox
import BackroadStatusMapboxUI

mapView.mapboxMap.onStyleLoaded.observe { _ in
    BackroadStatusMapLayers.applyCanonicalConditionColors(map: mapView.mapboxMap)
}
```

Both overloads iterate the same `BackroadStatusMapLayers.conditionLayerMapping` so the palette is identical across the two SDKs.

### Offline Road Data

For roads the user will tap while offline, you'll need to add the following integration to ensure that the data is available offline:

```swift
try await BackroadStatus.shared.downloadGeometry(bounds: regionBounds) { progress in
    // UI updates — fires off the main thread
}
```

`BackroadStatusReportView` automatically consults the offline cache before hitting the network, so the composer works for any road inside a region you've prefetched.

## Android

Jetpack Compose port lives under `android/` and mirrors the iOS layout as a Gradle multi-module project (`core`, `mapkit`, `composer-ui`, `maplibre-ui`, `mapbox-ui`). Namespace is `com.backroadstatus.sdk.*`, `minSdk = 26`, Kotlin 2.1 / AGP 8.7, Compose BOM.

### Install (Gradle)

Include the SDK as an included build or publish the modules to your own Maven repo, then:

```kotlin
// settings.gradle.kts
includeBuild("path/to/BackroadStatus-SDK/android")

// app/build.gradle.kts
dependencies {
    implementation("com.backroadstatus.sdk:core")
    implementation("com.backroadstatus.sdk:mapkit")
    implementation("com.backroadstatus.sdk:composer-ui")
    implementation("com.backroadstatus.sdk:maplibre-ui") // or :mapbox-ui
}
```

The Mapbox module expects `MAPBOX_DOWNLOADS_TOKEN` in `~/.gradle/gradle.properties` for the Mapbox Maven repo (same as the official Android quickstart).

### Location permission

The composer shows the device's current location on the preview map so users can see where they are while writing a report. Declare the permission in your app's **AndroidManifest.xml**:

```xml
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" />
<!-- or, if coarse accuracy is enough: -->
<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION" />
```

Request the runtime permission before presenting the composer — e.g. with `rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission())`. The composer no-ops the puck silently when neither permission is granted, so it still works without location access; it just won't draw the dot.

### Camera permission (optional)

When a user taps **Add photos**, the composer offers "Choose from library" by default. To additionally let them capture a new photo without leaving the app, declare the camera permission in your app's **AndroidManifest.xml**:

```xml
<uses-permission android:name="android.permission.CAMERA" />
```

With that line present, **Add photos** opens a chooser with both **Take photo** and **Choose from library**. The composer handles the runtime permission prompt itself the first time the user taps **Take photo**. Captured JPEGs are written through a `FileProvider` the SDK ships internally (authority `${applicationId}.backroadstatus.fileprovider`) backed by the app's cache directory, so there's nothing else to wire up.

If the permission isn't declared, the button falls back to library-only — no code change needed in your integration.

### Configure

```kotlin
class YourApp : Application() {
    override fun onCreate() {
        super.onCreate()
        BackroadStatus.configure(
            context = this,
            clientId = "<your-client-id>",
            redirectUri = "com.yourcompany.yourapp://oauth/callback",
            issuer = "https://backroadstatus.com",
        )
    }
}
```

Register the redirect scheme as an `AppAuthRedirectActivity` intent-filter in your `AndroidManifest.xml` — same pattern as AppAuth-Android's README.

### Present the composer

```kotlin
BackroadStatusReportScreen(
    roadId = tappedRoad.id,
    mapStyleUrl = yourStyleUrl,
    onDismiss = { navController.popBackStack() },
) { binding ->
    MapLibreComposerMap(binding = binding)  // or MapboxComposerMap(binding = binding)
}
```

Pending submissions:

```kotlin
BackroadStatusPendingBulletinsScreen(
    mapStyleUrl = yourStyleUrl,
    onDismiss = { navController.popBackStack() },
) { binding -> MapLibreComposerMap(binding = binding) }
```

### Align your main map's palette with the composer

```kotlin
// MapLibre
mapView.getMapAsync { map ->
    map.setStyle(url) { style ->
        BackroadStatusMapLayers.applyCanonicalConditionColors(style)
    }
}

// Mapbox
mapView.mapboxMap.loadStyle(url) { style ->
    BackroadStatusMapLayers.applyCanonicalConditionColors(style)
}
```

### Offline Road Data

```kotlin
BackroadStatus.shared.downloadGeometry(
    context = this,
    bounds = regionBounds,
) { progress -> /* UI updates — fires off the main thread */ }
```

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE) for the full text.