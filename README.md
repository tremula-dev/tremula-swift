# tremula-swift

Official Swift 6 client SDK for [Tremula](https://github.com/stephenbelanger/tremula) — featuring zero third-party dependencies, full async/await multiplexing, restricted RFC 8949 CBOR framing, live push subscriptions (`AsyncSequence`), and topology-aware cluster routing with idempotent write retries.

## Features

- **Zero external dependencies** — built purely on `Foundation`, POSIX sockets (`Darwin`/`Glibc`), and `Network.framework` TLS on Apple platforms.
- **Swift 6 strict concurrency** — `Sendable` value types, async/await multiplexed `TremulaClient` and `TremulaClusterClient`.
- **Native `Codable` object mapping** — `TremulaEncoder` / `TremulaDecoder` plus typed `get(_:as:)`, `set(_:encodable:)`, and `merge(_:encodable:)` directly mapping Swift models to/from native CBOR wire types (`Date` -> Tag 0 RFC 3339, `Data` -> CBOR bytes, `Set<T>` -> Tag 258 sets).
- **Full wire protocol parity** — 8-byte big-endian framing, out-of-order response demultiplexing, `NO_REPLY`, coalesced pipelines, prepared path handles (`"PH"`), and binary path IR (`"PI"`).
- **Rich data types & queries** — hierarchical JSON-like trees, filter queries, atomic guarded batches, leases, lists, CBOR Tag 258 sets, sorted sets, streams + consumer groups, Bloom filters, HyperLogLogs, time series + aggregation, bitmaps, and secondary indexes.
- **Live subscriptions** — `watch`, `streamFollow`, and `liveQuery` exposed as `AsyncSequence` (`TremulaSubscription`) with timeout support and backpressure lag detection.
- **Topology-aware `TremulaClusterClient`** — automatic `cluster.topology` discovery, FNV-1a 64-bit slot routing, 1,500 ms read-your-writes stickiness, per-slot `write_id` idempotent retries, and parallel multi-slot pipelining.
- **Identities, gates, and plugins** — requests on behalf of users, methods of objects, and WebAssembly components that are attached while the cluster is in use.

## Installation

Add `tremula-swift` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/stephenbelanger/tremula-swift.git", from: "0.1.0"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "Tremula", package: "tremula-swift"),
        ]
    ),
]
```

Requires Swift 6.0+ (macOS 14+, iOS 17+, or Linux).

## Standalone Usage

```swift
import Tremula

let client = try await TremulaClient.connect(host: "127.0.0.1", port: 7420, token: "my-secret")
defer { Task { await client.close() } }

// Hierarchical values & filter queries
try await client.set("users.alice", value: [
    "name": "Alice",
    "cart": [
        ["sku": "A1", "qty": 2],
        ["sku": "B2", "qty": 1],
    ],
])

let skus = try await client.get("users.alice.cart[?(@.qty > 1)].sku")
print(skus) // ["A1"]

// Atomic guarded batch
let batch = try await client.batch(
    [
        TremulaRequest("incr", path: "users.alice.credits", value: 50),
        TremulaRequest("set", path: "users.alice.tier", value: "pro"),
    ],
    guards: [["path": "users.alice.name", "op": "==", "value": "Alice"]]
)
print(batch["committed"]?.boolValue == true)

// Pipelining
let results = try await client.pipeline([
    TremulaRequest("set", path: "k1", value: 1),
    TremulaRequest("incr", path: "k1", value: 4),
    TremulaRequest("get", path: "k1"),
])
print(results[2].intValue == 5)

// Live subscriptions (AsyncSequence)
let sub = try await client.watch("users.alice")
Task {
    for await event in sub {
        print("Change event:", event)
    }
}
try await client.set("users.alice.status", value: "online")
try await client.unsubscribe(sub)
```

### Codable Object Mapping

Both `TremulaClient` and `TremulaClusterClient` support direct `Codable` encoding and decoding via `TremulaEncoder` / `TremulaDecoder` without intermediate JSON serialization. `Date` maps natively to CBOR Tag 0 RFC 3339 timestamps (`.time`), `Data` maps to CBOR byte strings (`.bytes`), and `Set<T>` maps to CBOR Tag 258 sets (and decodes from either `.set` or `.array`).

```swift
struct CartItem: Codable {
    let sku: String
    let qty: Int
}

struct Session: Codable {
    let user: String
    let views: Int
    let createdAt: Date
    let tags: Set<String>
    let cart: [CartItem]

    enum CodingKeys: String, CodingKey {
        case user, views, tags, cart
        case createdAt = "created_at"
    }
}

try await client.set("sessions.s1", encodable: Session(
    user: "alice",
    views: 0,
    createdAt: Date(),
    tags: ["vip", "swift"],
    cart: [CartItem(sku: "A1", qty: 2)]
))

// Surgically mutate a nested field in place, then decode the full struct back
try await client.incr("sessions.s1.views")
if let session = try await client.get("sessions.s1", as: Session.self) {
    print(session.user, session.views) // alice 1
}
```

### TLS & Unix Sockets

```swift
// TLS with system trust
let secure = try await TremulaClient.connect(host: "db.example.com", port: 7420, tls: true)

// TLS with custom CA certificate and SNI server name
let customTLS = TLSConfiguration(
    enabled: true,
    serverName: "tremula.internal",
    caCertificate: caPEMData
)
let internalClient = try await TremulaClient.connect(host: "10.0.0.5", port: 7420, tls: customTLS)

// Unix domain socket
let unixClient = try await TremulaClient.connectUnix(path: "/tmp/tremula.sock")
```

## Cluster Usage

```swift
import Tremula

let cluster = try await TremulaClusterClient.connect(
    seeds: [("127.0.0.1", 7420), ("127.0.0.1", 7421), ("127.0.0.1", 7422)],
    token: "cluster-token",
    writeTimeout: .seconds(10)
)
defer { Task { await cluster.close() } }

// Routes writes directly to the slot primary with automatic write_id retries
try await cluster.set("sessions.s1.user", value: "alice", consistency: "durable")

// Read-your-writes stickiness automatically routes reads to primary for 1,500 ms
let user = try await cluster.get("sessions.s1.user")
print(user.stringValue ?? "")

// Multi-slot pipelining fans out in parallel and preserves per-slot ordering
let responses = try await cluster.pipeline([
    TremulaRequest("set", path: "sessions.s1.count", value: 1, opts: ["consistency": "replicated"]),
    TremulaRequest("set", path: "sessions.s2.count", value: 2, opts: ["consistency": "replicated"]),
    TremulaRequest("get", path: "sessions.s1.count"),
    TremulaRequest("get", path: "sessions.s2.count"),
])
```

## Users, Gates and Methods

Gates decide on the server who may do what with an object (see `guides/GATES.md` of the server). A client on behalf of a user sends the identity of that user with everything it does, including pipelines, batches and subscriptions:

```swift
let ada = try client.withIdentity(["user": 17])
try await ada.get("orders.1") // an error with the code DENIED if that isn't for them
```

The identity can be any `TremulaValue`, or anything `Encodable` with `withIdentity(encodable:)`, and only the gates know what it means. A request without one is from the application itself, so `withIdentity(nil)` throws. `TremulaClusterClient` has the same. The view uses the connections of its client, can't close them, and replaces an `identity` in the options of a single request.

Objects with a class have methods, which run where the object is:

```swift
let total = try await client.callMethod("orders.1.add_item", arguments: ["sku": "KB-01"])
```

Attaching a gate, or another component, to objects on all nodes, while they are in use:

```swift
let order = try await client.pluginPut(Data(contentsOf: orderWasm))
// Only counts what it would refuse
try await client.pluginAttach(pattern: "orders.*", name: "order", component: order, report: true)
// What it would refuse of what is there already
print(try await client.gateCheck())
// An error if there is any of that
try await client.pluginAttach(pattern: "orders.*", name: "order", report: false)
try await client.pluginRollBack(pattern: "orders.*", name: "order")
```

`pluginDetach`, `pluginList` and `pluginPrune` do the rest. Going back is never repeated automatically, because doing it twice would undo it: after an error that leaves the outcome open, look at `pluginList`. The same is true of everything that changes plugins in a pipeline of a `TremulaClusterClient`. All of these go to the same node, but the server may still work on several at a time, so wait for one change before the next.

What the server refuses is a `TremulaError` with a `code`, such as `DENIED`, `REFUSED` or `INVALIDDATA`.

## Testing

```bash
swift test
```

Integration tests automatically run against the `tremula` server binary at `TREMULA_BIN` (defaulting to `/Users/stephenbelanger/Code/crystal/tremula/tremula/bin/tremula`) and skip cleanly when the binary is not present. Those for gates and plugins (`GateTests`) only run if `TREMULA_BIN` is set.

## License

MIT — see [LICENSE](LICENSE).
