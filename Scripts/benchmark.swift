// Run with ruby Scripts/benchmark.rb. Keep the workloads on the public API so a client pays the real
// cross-module costs of generic dispatch, conversion, and observation.
import Combine
import Foundation
import PersistentKeyValueKit

@inline(never)
func measure(_ name: String, iterations: Int, expected: Int = 1, _ operation: (Int) throws -> Int) rethrows {
    var samples: [Double] = []

    for round in 0 ... 5 {
        let count = round == 0 ? max(1, iterations / 10) : iterations
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let total = try autoreleasepool {
            var total = 0
            for index in 0 ..< count {
                total &+= try operation(index)
            }

            return total
        }
        let elapsed = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        precondition(total == count &* expected, "Unexpected result for \(name)")

        if round > 0 {
            samples.append(Double(elapsed) / Double(count))
        }
    }

    print(([name] + samples.map { String($0) }).joined(separator: "\t"))
}

struct Choice: Equatable, KeyValuePersistible, RawRepresentable {
    let rawValue: Int

    static var persistentKeyValueRepresentation: some PersistentKeyValueRepresentation<Self> {
        RawRepresentablePersistentKeyValueRepresentation()
    }
}

func measureStorage() throws {
    let suite = "PersistentKeyValueKit.benchmark.\(UUID().uuidString)"
    let defaults = UserDefaults.migratable(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let memory = InMemoryPersistentKeyValueStore()
    let count = PersistentKey("application.settings.numberOfVisits", defaultValue: -1)
    let missing = PersistentKey("missing", defaultValue: -1)
    let related = [
        PersistentKey("application.settings.numberOfVisits", defaultValue: -1),
        PersistentKey("application.settings.numberOfShares", defaultValue: -1),
    ]
    memory.set(count, to: 42)
    defaults.set(count, to: 42)

    measure("Hash a typed key", iterations: 100_000, expected: count.hashValue) { _ in count.hashValue }
    measure("Compare typed keys with a common prefix", iterations: 100_000) { index in
        count == related[index % 2] ? 2 : 0
    }
    measure("Memory read", iterations: 100_000, expected: 42) { _ in memory.get(count) }
    measure("Memory read with default", iterations: 100_000, expected: -1) { _ in memory.get(missing) }
    measure("Memory write", iterations: 100_000) { index in
        memory.set(count, to: index)
        return 1
    }
    precondition(memory.get(count) == 99_999)
    measure("UserDefaults read", iterations: 10_000, expected: 42) { _ in defaults.get(count) }

    let values = Array(0 ..< 512)
    let optional = values.map { $0.isMultiple(of: 4) ? nil : $0 }
    let optionalArrays = [optional, Array(optional.reversed())]
    let optionalKey = PersistentKey("optional", defaultValue: [Int?]())
    measure("Memory write, array of 512 optionals", iterations: 150) { index in
        memory.set(optionalKey, to: optionalArrays[index % 2])
        return 1
    }
    let compacted = optionalArrays[1].compactMap { $0 }
    precondition(memory.get(optionalKey) == compacted)
    measure("Memory read, array of 384 optionals", iterations: 500, expected: compacted.count) { _ in
        memory.get(optionalKey).count
    }

    let dictionary = Dictionary(uniqueKeysWithValues: values.map { ("field\($0)", $0) })
    let alternatives = [dictionary, dictionary.mapValues { $0 + 1 }]
    let optionalDictionaries = alternatives.map { dictionary in
        dictionary.mapValues { $0.isMultiple(of: 4) ? nil : $0 }
    }
    let optionalDictionaryKey = PersistentKey("optionalDictionary", defaultValue: [String: Int?]())
    measure("Memory write of 512 optional entries", iterations: 150) { index in
        memory.set(optionalDictionaryKey, to: optionalDictionaries[index % 2])
        return 1
    }
    let compactedDictionary = optionalDictionaries[1].compactMapValues { $0 }
    precondition(memory.get(optionalDictionaryKey) == compactedDictionary)
    measure("Memory read of 384 optional entries", iterations: 200, expected: compactedDictionary.count) { _ in
        memory.get(optionalDictionaryKey).count
    }
    let presentDictionaries = alternatives.map { $0.mapValues(Optional.some) }
    measure("Memory write, 512 non-nil Int? entries", iterations: 150) { index in
        memory.set(optionalDictionaryKey, to: presentDictionaries[index % 2])
        return 1
    }
    precondition(memory.get(optionalDictionaryKey) == presentDictionaries[1])

    try measureContainers(values, dictionaries: alternatives)
    measureTypedReads(memory: memory, defaults: defaults)

    let key = PersistentKey("settings", defaultValue: [String: Int]())
    defaults.set(key, to: dictionary)
    measure("UserDefaults read of 512 entries", iterations: 70, expected: dictionary.count) { _ in
        defaults.get(key).count
    }
    measure("UserDefaults write of 512 entries", iterations: 30) { index in
        defaults.set(key, to: alternatives[index % 2])
        return 1
    }
    precondition(defaults.get(key) == alternatives[1])

    let large = PersistentKey("large", defaultValue: [Int]())
    let numbers = Array(0 ..< 16_384)
    defaults.set(large, to: numbers)
    try measure("Copy 16,384 integers from UserDefaults", iterations: 2) { _ in
        let report = try defaults.copy(large, to: memory, onConflict: .overwriteDestination, tracking: .untracked)
        return report.outcomes.first?.status == .copied ? 1 : 0
    }
    precondition(memory.get(large) == numbers)
}

// A typed key can reach a representation through a protocol witness, with different costs from a direct call.
func measureTypedReads(memory: InMemoryPersistentKeyValueStore, defaults: UserDefaults) {
    let choice = PersistentKey("choice", defaultValue: Choice(rawValue: -1))
    memory.set(choice, to: Choice(rawValue: 42))
    measure("Memory read of a choice", iterations: 100_000, expected: 42) { _ in
        memory.get(choice).rawValue
    }

    let choices = PersistentKey("choices", defaultValue: [String: Choice]())
    for count in [1, 8] {
        let values = Dictionary(uniqueKeysWithValues: (0 ..< count).map { ("item\($0)", Choice(rawValue: $0)) })
        defaults.set(choices, to: values)
        measure("UserDefaults read of [String: Choice] via proxies, count \(count)", iterations: 2_000, expected: count) { _ in
            defaults.get(choices).count
        }
        precondition(defaults.get(choices) == values)

        if count == 8 {
            memory.set(choices, to: values)
            measure("Memory read of 8 choices", iterations: 100_000, expected: count) { _ in
                memory.get(choices).count
            }
            precondition(memory.get(choices) == values)
        }
    }

    let optional = PersistentKey("optional", defaultValue: [Int?]())
    for count in [6, 384] {
        let values = Array(0 ..< count)
        defaults.set(values, forKey: optional.id)
        let name = "UserDefaults read of \(count) optional integers"
        measure(name, iterations: 18_000 / count, expected: count) { _ in
            defaults.get(optional).count
        }
        precondition(defaults.get(optional) == values.map(Optional.some))
    }
}

func measureContainers(_ values: [Int], dictionaries alternatives: [[String: Int]]) throws {
    let dictionary = alternatives[0]
    let choices = dictionary.mapValues(Choice.init(rawValue:))
    let choiceArray = values.map(Choice.init(rawValue:))
    let arrayEntries: [Any] = values.map { $0 as Any }
    let key = PersistentKey("settings", defaultValue: [String: Int]())
    let entries = dictionary.mapValues { $0 as Any }
    let stored: [String: Any] = [key.id: entries]
    var result: [String: Any] = [:]

    measure("Encode array of 512 integers", iterations: 1_000, expected: values.count) { _ in
        [Int].set(key.id, to: values, in: &result)
        return (result[key.id] as! [Any]).count
    }
    precondition(result[key.id] as? [Int] == values)
    measure("Encode 512 choices via proxies (array)", iterations: 300, expected: choiceArray.count) { _ in
        [Choice].set(key.id, to: choiceArray, in: &result)
        return (result[key.id] as! [Any]).count
    }
    precondition(result[key.id] as? [Int] == values)
    try measure("Checked decode, 512 choices via proxies (array)", iterations: 150, expected: choiceArray.count) { _ in
        try [Choice].decode(storageObject: arrayEntries, format: .propertyList).count
    }
    let decodedArray = try [Choice].decode(storageObject: arrayEntries, format: .propertyList)
    precondition(decodedArray == choiceArray)
    measure("Encode dictionary of 512 integers", iterations: 300, expected: dictionary.count) { index in
        [String: Int].set(key.id, to: alternatives[index % 2], in: &result)
        return (result[key.id] as! [String: Any]).count
    }
    precondition(result[key.id] as? [String: Int] == alternatives[1])
    measure("Encode 512 choices via proxies (dictionary)", iterations: 300, expected: choices.count) { _ in
        [String: Choice].set(key.id, to: choices, in: &result)
        return (result[key.id] as! [String: Any]).count
    }
    precondition(result[key.id] as? [String: Int] == dictionary)
    let optionalChoices = choices.mapValues { $0.rawValue.isMultiple(of: 4) ? nil : $0 }
    let present = optionalChoices.compactMapValues { $0?.rawValue }
    measure(
        "Encode 512 optional choices via proxies (dictionary)",
        iterations: 150,
        expected: present.count
    ) { _ in
        [String: Choice?].set(key.id, to: optionalChoices, in: &result)
        return (result[key.id] as! [String: Any]).count
    }
    precondition(result[key.id] as? [String: Int] == present)
    measure("Decode dictionary of 512 integers", iterations: 200, expected: dictionary.count) { _ in
        [String: Int].get(key.id, from: stored)!.count
    }
    measure("Decode 512 choices via proxies (dictionary)", iterations: 150, expected: choices.count) { _ in
        [String: Choice].get(key.id, from: stored)!.count
    }
    precondition([String: Choice].get(key.id, from: stored) == choices)
    measure("Decode 512 optional integer entries", iterations: 200, expected: dictionary.count) { _ in
        [String: Int?].get(key.id, from: stored)!.count
    }
    precondition([String: Int?].get(key.id, from: stored) == dictionary.mapValues(Optional.some))
    try measure(
        "Checked encode, 512 choices via proxies (dictionary)",
        iterations: 150,
        expected: choices.count
    ) { _ in
        (try choices.encode(format: .propertyList) as! [String: Any]).count
    }
    try measure("Checked decode of 512 integers", iterations: 150, expected: dictionary.count) { _ in
        try [String: Int].decode(storageObject: entries, format: .propertyList).count
    }

    let encoded = try choices.encode(format: .propertyList)
    let decoded = try [String: Int].decode(storageObject: entries, format: .propertyList)
    precondition(encoded as? [String: Int] == dictionary && decoded == dictionary)
}

func measureReports() {
    let keys = (0 ..< 1_024).map { PersistentKey("setting\($0)", defaultValue: 0) }
    let outcomes = keys.map { PersistentKeyMigrationReport.Outcome(sourceKeyID: $0.id, status: .copied) }

    measure("Build report with 1,024 outcomes", iterations: 5_000, expected: outcomes.count) { _ in
        PersistentKeyMigrationReport(outcomes: outcomes, completion: .untracked).outcomes.count
    }
    measure("Build report and look up one key", iterations: 300) { index in
        let report = PersistentKeyMigrationReport(outcomes: outcomes, completion: .untracked)
        return report.outcome(for: keys[(index * 347) % keys.count])?.status == .copied ? 1 : 0
    }
    measure("Build report and look up the first two keys", iterations: 500, expected: 2) { _ in
        let report = PersistentKeyMigrationReport(outcomes: outcomes, completion: .untracked)
        return keys.prefix(2).reduce(0) { $0 + (report.outcome(for: $1)?.status == .copied ? 1 : 0) }
    }
    measure("Build report and look up 1,024 keys", iterations: 2, expected: keys.count) { _ in
        let report = PersistentKeyMigrationReport(outcomes: outcomes, completion: .untracked)
        return keys.reduce(0) { $0 + (report.outcome(for: $1)?.status == .copied ? 1 : 0) }
    }
}

func measureBufferedChanges() async {
    let memory = InMemoryPersistentKeyValueStore()
    let key = PersistentKey("count", defaultValue: -1)
    var iterator = key.changes(in: memory).makeAsyncIterator()
    let iterations = 10_000
    measure("Memory write, async stream buffering the latest value", iterations: iterations) { index in
        memory.set(key, to: index)
        return 1
    }

    let latest = await iterator.next()
    precondition(latest == iterations - 1)
}

func measureDemand() {
    let memory = InMemoryPersistentKeyValueStore()
    let key = PersistentKey("count", defaultValue: -1)
    let iterations = 10_000
    memory.set(key, to: 42)

    for initial in [false, true] {
        let name = initial ? "Subscribe, receive current value and cancel" : "Subscribe to changes and cancel"
        measure(name, iterations: 2_000, expected: initial ? 42 : 0) { _ in
            var received = 0
            let subscription = key.publisher(in: memory, emitsInitialValue: initial).sink { received += $0 }
            subscription.cancel()
            return received
        }
    }

    let modes: [(String, Subscribers.Demand, Subscribers.Demand)] = [
        ("no demand", .none, .none),
        ("unlimited demand", .unlimited, .none),
        ("replenished demand", .max(1), .max(1)),
    ]

    for (name, initial, additional) in modes {
        var subscription: (any Subscription)?
        var received: Int?
        let subscriber = AnySubscriber<Int, Never>(
            receiveSubscription: {
                subscription = $0
                if initial != .none { $0.request(initial) }
            },
            receiveValue: {
                received = $0
                return additional
            }
        )
        memory.changesPublisher(for: key).subscribe(subscriber)
        defer { subscription?.cancel() }

        measure("Memory write, Combine \(name)", iterations: iterations) { index in
            memory.set(key, to: index)
            return received == (initial == .none ? nil : index) ? 1 : 0
        }
        if initial == .none {
            precondition(received == nil)
            subscription?.request(.max(1))
        }
        precondition(received == iterations - 1)
    }
}

// Exercise notification delivery without writing any iCloud data.
final class Store: NSUbiquitousKeyValueStore {
    override func removeObject(forKey key: String) {}
}

final class Observer: NSObject {
    var calls = 0

    @objc func receive(_ notification: NSNotification) {
        calls += 1
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        calls += 1
    }
}

func measureDefaultsNotifications() {
    let suite = "PersistentKeyValueKit.benchmark.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let key = PersistentKey("dotted.key", defaultValue: 0)
    let observers = (0 ..< 256).map { _ in Observer() }
    let first = observers[0]
    measure("Register and remove a defaults observer", iterations: 2_000) { _ in
        defaults.register(observer: first, for: key, with: nil, and: #selector(Observer.receive(_:)))
        defaults.deregister(first, for: key, context: nil)
        return 1
    }

    for observer in observers {
        defaults.register(observer: observer, for: key, with: nil, and: #selector(Observer.receive(_:)))
    }
    defer {
        for observer in observers {
            defaults.deregister(observer, for: key, context: nil)
        }
        defaults.removePersistentDomain(forName: suite)
    }

    let notification = Notification(name: UserDefaults.didChangeNotification, object: defaults)
    measure("Unchanged defaults key with 256 observers", iterations: 5_000) { _ in
        NotificationCenter.default.post(notification)
        return 1
    }
    precondition(observers.allSatisfy { $0.calls == 0 })
    defaults.set(key, to: 1)
    NotificationCenter.default.post(notification)
    precondition(observers.allSatisfy { $0.calls == 1 })
}

func measureNotifications(registrations: Int) {
    let store = Store()
    let observer = Observer()
    let keys = (0 ..< registrations).map { PersistentKey("observed.\($0)", defaultValue: 0) }
    if registrations == 1, let key = keys.first {
        measure("Register and remove an iCloud observer", iterations: 5_000) { _ in
            store.register(observer: observer, for: key, with: nil, and: #selector(Observer.receive(_:)))
            store.deregister(observer, for: key, context: nil)
            return 1
        }
    }
    for key in keys {
        store.register(observer: observer, for: key, with: nil, and: #selector(Observer.receive(_:)))
    }
    defer {
        for key in keys {
            store.deregister(observer, for: key, context: nil)
        }
    }

    let local = keys.first ?? PersistentKey("unobserved", defaultValue: 0)
    let iterations = registrations <= 1 ? 5_000 : 200
    let scope = registrations == 1 ? "1 key observed" : "\(registrations) keys observed"
    let removal = "iCloud removal notification, \(scope)"
    measure(removal, iterations: iterations, expected: min(registrations, 1)) { _ in
        observer.calls = 0
        store.remove(local)
        return observer.calls
    }
    guard let first = keys.first else {
        store.register(observer: observer, for: local, with: nil, and: #selector(Observer.receive(_:)))
        store.deregister(observer, for: local, context: nil)
        measure("iCloud removal notification after deregistration", iterations: iterations, expected: 0) { _ in
            store.remove(local)
            return observer.calls
        }
        return
    }

    for (key, hits) in [(first.id, 1), ("unobserved", 0)] {
        let notification = Notification(
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            userInfo: [
                NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
                NSUbiquitousKeyValueStoreChangedKeysKey: [key],
            ]
        )
        let name = "Simulated external post, \(scope), \(hits) matching"
        measure(name, iterations: iterations, expected: hits) { _ in
            observer.calls = 0
            NotificationCenter.default.post(notification)
            return observer.calls
        }
    }
}

try measureStorage()
measureReports()
measureDemand()
measureDefaultsNotifications()
measureNotifications(registrations: 0)
measureNotifications(registrations: 1)
measureNotifications(registrations: 256)
await measureBufferedChanges()
