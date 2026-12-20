# brainframe_sync_flutter

Peer discovery for [`brainframe_sync`](../README.md) on Android and iOS. Each
platform has its own rules for the local network, so the core package can't
cover them in plain Dart.

> **Status: early.** Android works on a real phone, but the Android 17
> permission prompt is untested. The iOS code compiles, but has not run on any
> device.

```dart
final discovery = createPeerDiscovery();
discovery.events.listen((event) => print(event));
await discovery.start(port: myListeningPort);
```

`createPeerDiscovery()` picks the implementation:

| Platform | Implementation | How |
| --- | --- | --- |
| Android | `AndroidDiscovery` | `brainframe_sync`'s own mDNS code, with a multicast lock and the local network permission |
| iOS | `IosDiscovery` | The system's Bonjour service |
| Desktop | `MdnsDiscovery` | `brainframe_sync`'s own mDNS code |

## Setting up your app

### Android

Nothing, until your app targets Android 17 (API 37). Then add this to its
`AndroidManifest.xml`, and the plugin asks the user when discovery starts:

```xml
<uses-permission android:name="android.permission.ACCESS_LOCAL_NETWORK" />
```

Don't add it earlier: Android asks apps that target older versions not to
declare it.

### iOS

Add both of these to `Info.plist`:

```xml
<key>NSBonjourServices</key>
<array>
    <string>_brainframe._tcp</string>
</array>
<key>NSLocalNetworkUsageDescription</key>
<string>Finds your other BrainFrame devices on this network.</string>
```

iOS asks the user the first time discovery runs. The simulator doesn't apply
these rules, so test on a real device.

## Trying it

The example app lists the peers it finds. Run it on a phone, and the desktop
demo on a computer on the same network:

```bash
cd example && flutter run           # on the phone
dart run example/discover.dart      # in brainframe-sync, on the computer
```

## License

[Mozilla Public License 2.0](LICENSE), like `brainframe_sync`.
