/// Least-recently-used cache bounded by its number of entries and by their total cost. It does no locking.
struct LRUCache<Key: Hashable, Value> {
  fileprivate struct Entry {
    let value: Value
    let cost: Int
    var stamp: UInt64
  }

  private let maximumEntries: Int
  private let maximumCost: Int
  private var entries: [Key: Entry] = [:]
  private var cost = 0
  private var clock: UInt64 = 0

  init(maximumEntries: Int, maximumCost: Int) {
    self.maximumEntries = maximumEntries
    self.maximumCost = maximumCost
  }

  mutating func value(for key: Key) -> Value? {
    guard let index = entries.index(forKey: key) else { return nil }
    clock &+= 1
    entries.values[index].stamp = clock
    return entries.values[index].value
  }

  mutating func insert(_ value: Value, for key: Key, cost: Int) {
    if let replaced = entries.removeValue(forKey: key) { self.cost -= replaced.cost }
    clock &+= 1
    entries[key] = Entry(value: value, cost: cost, stamp: clock)
    self.cost += cost
    while entries.count > maximumEntries || self.cost > maximumCost,
      let oldest = entries.min(by: { $0.value.stamp < $1.value.stamp })
    {
      entries.removeValue(forKey: oldest.key)
      self.cost -= oldest.value.cost
    }
  }

  mutating func removeAll() {
    entries.removeAll()
    cost = 0
  }
}

extension LRUCache: Sendable where Key: Sendable, Value: Sendable {}
extension LRUCache.Entry: Sendable where Key: Sendable, Value: Sendable {}
