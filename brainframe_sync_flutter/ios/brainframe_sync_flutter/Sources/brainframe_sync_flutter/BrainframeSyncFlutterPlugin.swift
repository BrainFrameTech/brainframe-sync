// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Flutter
import Network
import dnssd

/// Announces this device and browses for peers through Bonjour, for
/// brainframe_sync's IosDiscovery. The Dart side checks everything reported
/// here before believing it.
///
/// Everything runs on the main queue: Flutter calls arrive there, and every
/// Bonjour operation is attached to it.
public final class BrainframeSyncFlutterPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  /// The most peers followed at once, matching the Dart table.
  static let maxServices = 64
  /// The most address lookups in progress at once. A peer that appears while
  /// this many are in progress is skipped, and Bonjour won't report it again.
  static let maxLookups = 16
  /// How long a lookup may take before it is given up.
  static let lookupTimeout: TimeInterval = 5

  private var sink: FlutterEventSink?
  /// Holds the address records for our own random host name.
  private var hostRecords: DNSServiceRef?
  private var registration: DNSServiceRef?
  private var browser: DNSServiceRef?
  private var pendingStart: FlutterResult?
  private var serviceType = ""
  /// Every service seen, by interface and name.
  private var services = Set<ServiceKey>()
  private var lookups = [ServiceKey: Lookup]()
  private var monitor: NWPathMonitor?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = BrainframeSyncFlutterPlugin()
    let methods = FlutterMethodChannel(
      name: "tech.brainframe.sync/discovery", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: methods)
    let events = FlutterEventChannel(
      name: "tech.brainframe.sync/discovery/events", binaryMessenger: registrar.messenger())
    events.setStreamHandler(instance)
  }

  deinit {
    stop()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "start":
      start(call.arguments, result)
    case "stop":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    sink = events
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  // MARK: Starting and stopping

  private func start(_ arguments: Any?, _ result: @escaping FlutterResult) {
    guard registration == nil else {
      result(FlutterError(code: "running", message: "Discovery is already running", details: nil))
      return
    }
    guard let arguments = arguments as? [String: Any],
      let name = arguments["name"] as? String,
      let port = arguments["port"] as? Int, (1...65535).contains(port),
      let type = arguments["type"] as? String,
      let text = arguments["text"] as? [String],
      let record = Self.textRecord(text)
    else {
      result(FlutterError(code: "badArguments", message: "Unexpected arguments", details: nil))
      return
    }
    serviceType = type
    let context = Unmanaged.passUnretained(self).toOpaque()

    // Left to itself, Bonjour would give the device's own host name, which is
    // often based on the owner's name. Announce the random name instead.
    let host = "\(name).local"
    let hostError = registerHost(host, context)
    guard hostError == noError else {
      stop()
      result(Self.flutterError(hostError, "Bonjour refused the host name"))
      return
    }

    var registerRef: DNSServiceRef?
    let registerError = record.withUnsafeBytes { bytes in
      DNSServiceRegister(
        &registerRef, DNSServiceFlags(kDNSServiceFlagsNoAutoRename), 0, name, type, nil, host,
        UInt16(port).bigEndian, UInt16(bytes.count), bytes.baseAddress, registerReply, context)
    }
    guard registerError == noError, let registerRef else {
      stop()
      result(Self.flutterError(registerError, "Bonjour refused the announcement"))
      return
    }
    DNSServiceSetDispatchQueue(registerRef, .main)
    registration = registerRef
    // Answered once Bonjour confirms the announcement; see registered(_:).
    pendingStart = result

    var browseRef: DNSServiceRef?
    let browseError = DNSServiceBrowse(&browseRef, 0, 0, type, nil, browseReply, context)
    guard browseError == noError, let browseRef else {
      fail(browseError, "Bonjour refused to browse")
      return
    }
    DNSServiceSetDispatchQueue(browseRef, .main)
    browser = browseRef
    watchNetwork()
  }

  private func stop() {
    monitor?.cancel()
    monitor = nil
    for lookup in lookups.values {
      lookup.cancel()
    }
    lookups.removeAll()
    services.removeAll()
    if let browser {
      DNSServiceRefDeallocate(browser)
    }
    browser = nil
    if let registration {
      DNSServiceRefDeallocate(registration)
    }
    registration = nil
    // Removes every address record registered through it.
    if let hostRecords {
      DNSServiceRefDeallocate(hostRecords)
    }
    hostRecords = nil
    pendingStart?(FlutterError(code: "stopped", message: "Stopped while starting", details: nil))
    pendingStart = nil
  }

  /// Registers an address record for [host] on each network this device is on.
  /// A network change restarts discovery, which registers them again.
  private func registerHost(_ host: String, _ context: UnsafeMutableRawPointer)
    -> DNSServiceErrorType
  {
    var connection: DNSServiceRef?
    let error = DNSServiceCreateConnection(&connection)
    guard error == noError, let connection else { return error }
    DNSServiceSetDispatchQueue(connection, .main)
    hostRecords = connection
    for (interface, address) in Self.localAddresses() {
      var raw = address
      var record: DNSRecordRef?
      let recordError = DNSServiceRegisterRecord(
        connection, &record, DNSServiceFlags(kDNSServiceFlagsUnique), interface, host,
        UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN),
        UInt16(MemoryLayout<in_addr>.size), &raw, 120, recordReply, context)
      // One unusable network shouldn't stop the others.
      if recordError == policyDenied { return recordError }
    }
    return noError
  }

  /// Each IPv4 address that can carry multicast, with its interface index.
  private static func localAddresses() -> [(UInt32, in_addr)] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return [] }
    defer { freeifaddrs(first) }
    var found = [(UInt32, in_addr)]()
    var next = first
    while let entry = next {
      next = entry.pointee.ifa_next
      let flags = Int32(entry.pointee.ifa_flags)
      guard let address = entry.pointee.ifa_addr,
        address.pointee.sa_family == sa_family_t(AF_INET),
        flags & IFF_UP != 0, flags & IFF_MULTICAST != 0, flags & IFF_LOOPBACK == 0
      else { continue }
      let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr
      }
      found.append((if_nametoindex(entry.pointee.ifa_name), ipv4))
    }
    return found
  }

  fileprivate func recordRegistered(_ error: DNSServiceErrorType) {
    if error != noError {
      fail(error, "Bonjour withdrew the host name")
    }
  }

  /// Tells Dart when the networks change, so it can start again under a new
  /// name.
  private func watchNetwork() {
    let monitor = NWPathMonitor()
    var isFirst = true
    monitor.pathUpdateHandler = { [weak self] _ in
      // The first update describes the network as it already is.
      if isFirst {
        isFirst = false
        return
      }
      self?.send(["event": "networkChanged"])
    }
    monitor.start(queue: .main)
    self.monitor = monitor
  }

  // MARK: Bonjour replies

  fileprivate func registered(_ error: DNSServiceErrorType) {
    guard let pendingStart else {
      // A failure after starting, such as losing access to the network.
      if error != noError {
        sink?(Self.flutterError(error, "Bonjour withdrew the announcement"))
      }
      return
    }
    self.pendingStart = nil
    if error == noError {
      pendingStart(nil)
    } else {
      pendingStart(Self.flutterError(error, "Bonjour refused the announcement"))
      stop()
    }
  }

  fileprivate func browsed(
    _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
    _ name: String, _ domain: String
  ) {
    guard error == noError else {
      fail(error, "Bonjour stopped browsing")
      return
    }
    let key = ServiceKey(interface: interface, name: name)
    if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
      guard !services.contains(key), services.count < Self.maxServices,
        lookups.count < Self.maxLookups
      else { return }
      services.insert(key)
      look(up: key, domain: domain)
    } else {
      guard services.remove(key) != nil else { return }
      lookups.removeValue(forKey: key)?.cancel()
      if !services.contains(where: { $0.name == name }) {
        send(["event": "lost", "name": name])
      }
    }
  }

  private func look(up key: ServiceKey, domain: String) {
    let lookup = Lookup(plugin: self, key: key)
    let context = Unmanaged.passUnretained(lookup).toOpaque()
    var ref: DNSServiceRef?
    let error = DNSServiceResolve(
      &ref, 0, key.interface, key.name, serviceType, domain, resolveReply, context)
    guard error == noError, let ref else { return }
    DNSServiceSetDispatchQueue(ref, .main)
    lookup.ref = ref
    lookups[key] = lookup
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.lookupTimeout) { [weak self, weak lookup] in
      guard let self, let lookup, self.lookups[key] === lookup else { return }
      self.finish(lookup)
    }
  }

  fileprivate func resolved(_ lookup: Lookup, host: String, port: UInt16, text: [String]) {
    lookup.cancel()
    lookup.port = Int(port)
    lookup.text = text
    let context = Unmanaged.passUnretained(lookup).toOpaque()
    var ref: DNSServiceRef?
    let error = DNSServiceGetAddrInfo(
      &ref, 0, lookup.key.interface, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host,
      addressReply, context)
    guard error == noError, let ref else {
      finish(lookup)
      return
    }
    DNSServiceSetDispatchQueue(ref, .main)
    lookup.ref = ref
  }

  fileprivate func found(_ lookup: Lookup, address: String, isLast: Bool) {
    send([
      "event": "found", "name": lookup.key.name, "address": address, "port": lookup.port,
      "text": lookup.text,
    ])
    if isLast {
      finish(lookup)
    }
  }

  fileprivate func finish(_ lookup: Lookup) {
    lookup.cancel()
    if lookups[lookup.key] === lookup {
      lookups.removeValue(forKey: lookup.key)
    }
  }

  private func fail(_ error: DNSServiceErrorType, _ message: String) {
    let flutterError = Self.flutterError(error, message)
    if let pendingStart {
      self.pendingStart = nil
      pendingStart(flutterError)
      stop()
    } else {
      sink?(flutterError)
    }
  }

  private func send(_ event: [String: Any]) {
    sink?(event)
  }

  // MARK: Helpers

  private static func flutterError(_ error: DNSServiceErrorType, _ message: String)
    -> FlutterError
  {
    let code = error == policyDenied ? "localNetworkDenied" : "bonjour"
    return FlutterError(code: code, message: message, details: Int(error))
  }

  /// Encodes [text] as a DNS-SD text record: each string preceded by its length.
  private static func textRecord(_ text: [String]) -> Data? {
    var record = Data()
    for entry in text {
      let bytes = Array(entry.utf8)
      guard bytes.count <= 255 else { return nil }
      record.append(UInt8(bytes.count))
      record.append(contentsOf: bytes)
    }
    return record
  }

  /// Reads a DNS-SD text record of [length] bytes, stopping at the first entry
  /// that runs past the end.
  fileprivate static func parseText(_ bytes: UnsafePointer<UInt8>?, _ length: Int) -> [String] {
    guard let bytes, length > 0 else { return [] }
    var entries = [String]()
    var at = 0
    while at < length {
      let size = Int(bytes[at])
      at += 1
      guard at + size <= length else { break }
      let entry = UnsafeBufferPointer(start: bytes + at, count: size)
      entries.append(String(decoding: entry, as: UTF8.self))
      at += size
    }
    return entries
  }
}

/// One service on one interface.
struct ServiceKey: Hashable {
  let interface: UInt32
  let name: String
}

/// Finding the address and port of one service: resolve, then look up the
/// host's IPv4 address.
final class Lookup {
  weak var plugin: BrainframeSyncFlutterPlugin?
  let key: ServiceKey
  var ref: DNSServiceRef?
  var port = 0
  var text = [String]()

  init(plugin: BrainframeSyncFlutterPlugin, key: ServiceKey) {
    self.plugin = plugin
    self.key = key
  }

  func cancel() {
    if let ref {
      DNSServiceRefDeallocate(ref)
    }
    ref = nil
  }

  deinit {
    cancel()
  }
}

// Bonjour's error codes, converted once: Swift imports the constants as Int,
// but the functions return DNSServiceErrorType.
private let noError = DNSServiceErrorType(kDNSServiceErr_NoError)
private let policyDenied = DNSServiceErrorType(kDNSServiceErr_PolicyDenied)

// Bonjour's callbacks are C functions, so they can't capture anything. Each
// gets back the object it was started for through its context pointer. The
// plugin and its lookups outlive the operations they start: each operation is
// deallocated, which ends its callbacks, before its object is released.

private func pluginFrom(_ context: UnsafeMutableRawPointer?) -> BrainframeSyncFlutterPlugin? {
  guard let context else { return nil }
  return Unmanaged<BrainframeSyncFlutterPlugin>.fromOpaque(context).takeUnretainedValue()
}

private func lookupFrom(_ context: UnsafeMutableRawPointer?) -> Lookup? {
  guard let context else { return nil }
  return Unmanaged<Lookup>.fromOpaque(context).takeUnretainedValue()
}

private let registerReply: DNSServiceRegisterReply = { _, _, error, _, _, _, context in
  pluginFrom(context)?.registered(error)
}

private let recordReply: DNSServiceRegisterRecordReply = { _, _, _, error, context in
  pluginFrom(context)?.recordRegistered(error)
}

private let browseReply: DNSServiceBrowseReply = {
  _, flags, interface, error, name, _, domain, context in
  guard let name, let domain else { return }
  pluginFrom(context)?.browsed(flags, interface, error, String(cString: name), String(cString: domain))
}

private let resolveReply: DNSServiceResolveReply = {
  _, _, _, error, _, host, port, textLength, text, context in
  guard let lookup = lookupFrom(context), let plugin = lookup.plugin else { return }
  guard error == noError, let host else {
    plugin.finish(lookup)
    return
  }
  plugin.resolved(
    lookup, host: String(cString: host), port: UInt16(bigEndian: port),
    text: BrainframeSyncFlutterPlugin.parseText(text, Int(textLength)))
}

private let addressReply: DNSServiceGetAddrInfoReply = {
  _, flags, _, error, _, address, _, context in
  guard let lookup = lookupFrom(context), let plugin = lookup.plugin else { return }
  let isLast = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0
  guard error == noError, let address,
    address.pointee.sa_family == sa_family_t(AF_INET)
  else {
    if isLast {
      plugin.finish(lookup)
    }
    return
  }
  var ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
  var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil else { return }
  plugin.found(lookup, address: String(cString: buffer), isLast: isLast)
}
