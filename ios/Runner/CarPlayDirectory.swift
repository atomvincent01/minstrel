import Foundation

/// One entry in CarPlay's lists, as the Dart car library describes it.
struct CarNode {
  let id: String
  let title: String
  let indexKey: String?
  let subtitle: String?
  let art: URL?
  let browsable: Bool
  let playable: Bool
  let current: Bool

  init?(_ map: [String: Any]) {
    guard let id = map["id"] as? String, let title = map["title"] as? String else { return nil }
    self.id = id
    self.title = title
    indexKey = map["indexKey"] as? String
    subtitle = map["subtitle"] as? String
    art = (map["art"] as? String).flatMap(URL.init(string:))
    browsable = map["browsable"] as? Bool ?? false
    playable = map["playable"] as? Bool ?? false
    current = map["current"] as? Bool ?? false
  }
}

/// One preference on the phone. A more restrictive car only clamps it
/// for this connection, without changing the saved choice.
struct CarPlayLimits: Equatable {
  static let standard = 100
  private static let choices = [standard, 200, 300, 400, 500, 750, 1000]
  private static let key = "carPlayListLimit"
  let maximum: Int
  let options: [Int]
  let selected: Int

  init(maximum: Int, defaults: UserDefaults = .standard) {
    self.maximum = max(1, maximum)
    var options = Self.choices.filter { $0 <= maximum }
    if self.maximum < Self.choices.last!, options.last != self.maximum {
      options.append(self.maximum)
    }
    self.options = options
    let saved = defaults.integer(forKey: Self.key)
    let preferred = saved > 0 ? saved : Self.standard
    selected = options.last(where: { $0 <= preferred }) ?? options[0]
  }

  func save(_ choice: Int, defaults: UserDefaults = .standard) {
    if options.contains(choice) { defaults.set(choice, forKey: Self.key) }
  }
}

/// A snapshot of one server folder. Changing filters never browses again.
/// Slices retain the original node IDs, including repeated playlist entries.
struct CarPlayDirectory {
  struct Group {
    let label: String
    let rows: ArraySlice<CarNode>
  }

  let node: CarNode
  private let all: [CarNode]
  let hasFolders: Bool
  private let alphabetical: Bool
  private var path: [Group] = []
  private(set) var showingList = false

  init(node: CarNode, rows: [CarNode]) {
    self.node = node
    all = rows
    hasFolders = rows.contains(where: \.browsable)
    alphabetical = rows.allSatisfy { $0.indexKey != nil }
  }

  var rows: ArraySlice<CarNode> { path.last?.rows ?? all[...] }
  func offersFilter(_ limits: CarPlayLimits) -> Bool {
    alphabetical && all.count > min(CarPlayLimits.standard, limits.maximum)
  }
  var filtered: Bool { !path.isEmpty }

  var title: String {
    if let group = path.last {
      return "\(node.title) · \(group.label) · \(rows.count) of \(all.count)"
    }
    return "\(node.title) · \(all.count)"
  }

  enum Action {
    case select(Group), list, back, reset
  }

  func applying(_ action: Action) -> Self {
    var next = self
    next.showingList = false
    switch action {
    case .select(let group): next.path.append(group)
    case .list: next.showingList = true
    case .back:
      if !showingList { _ = next.path.popLast() }
    case .reset: next.path.removeAll()
    }
    return next
  }

  /// Tracks, mixed folders and menus with shortcuts keep their original
  /// order. Only split those when the car would otherwise hide rows.
  func groups(_ limits: CarPlayLimits, slots: Int) -> [Group] {
    let limit = alphabetical ? limits.selected : limits.maximum
    guard rows.count > limit, !(showingList && rows.count <= limits.maximum) else { return [] }
    let slots = max(2, slots)
    guard alphabetical else { return numbered(rows, limit: limit, slots: slots) }

    let sorted = filtered ? rows : all.sorted { $0.indexKey! < $1.indexKey! }[...]
    let first = sorted.first!.indexKey!
    let last = sorted.last!.indexKey!
    guard first != last else { return numbered(sorted, limit: limit, slots: slots) }

    // Skip common prefixes in one step, even for thousands of similar names.
    let length = first.commonPrefix(with: last).count + 1
    var letters: [Group] = []
    var start = sorted.startIndex
    while start < sorted.endIndex {
      let prefix = sorted[start].indexKey!.prefix(length)
      var end = start + 1
      while end < sorted.endIndex, sorted[end].indexKey!.prefix(length) == prefix { end += 1 }
      letters.append(Group(label: String(prefix), rows: sorted[start..<end]))
      start = end
    }

    // Keep familiar boundaries when increasing the limit, unless doing so
    // would require another screen. A large letter can stand on its own.
    var ranges = pack(letters, in: sorted, limit: min(limit, CarPlayLimits.standard))
    if limit > CarPlayLimits.standard {
      ranges = pack(ranges, in: sorted, limit: limit)
      if ranges.count > slots { ranges = pack(letters, in: sorted, limit: limit) }
    }
    guard ranges.count > slots else { return ranges }
    return (0..<slots).map { i in
      let start = i * ranges.count / slots
      let end = (i + 1) * ranges.count / slots
      return merged(ranges[start..<end], in: sorted)
    }
  }

  /// Combine adjacent letters without splitting one that already fits.
  private func pack(_ groups: [Group], in sorted: ArraySlice<CarNode>, limit: Int) -> [Group] {
    var result: [Group] = []
    var start = 0
    while start < groups.count {
      var end = start + 1
      let lower = groups[start].rows.startIndex
      while end < groups.count, groups[end].rows.endIndex - lower <= limit { end += 1 }
      // Avoid a tiny final group when its neighbour can give up a letter.
      if end > start + 1, end < groups.count {
        let boundary = groups[end - 1].rows.startIndex
        let tail = sorted.endIndex - boundary
        if tail <= limit, sorted.endIndex - groups[end].rows.startIndex < boundary - lower {
          end -= 1
        }
      }
      result.append(merged(groups[start..<end], in: sorted))
      start = end
    }
    return result
  }

  private func merged(_ groups: ArraySlice<Group>, in sorted: ArraySlice<CarNode>) -> Group {
    let first = groups.first!, last = groups.last!
    if groups.count == 1 { return first }
    let left = first.rows.first!.indexKey!, right = last.rows.last!.indexKey!
    let width = left.commonPrefix(with: right).count + 1
    return Group(label: "\(left.prefix(width))–\(right.prefix(width))",
                 rows: sorted[first.rows.startIndex..<last.rows.endIndex])
  }

  private func numbered(_ rows: ArraySlice<CarNode>, limit: Int, slots: Int) -> [Group] {
    let size = max(limit, (rows.count + slots - 1) / slots)
    return stride(from: rows.startIndex, to: rows.endIndex, by: size).map { start in
      let end = min(start + size, rows.endIndex)
      return Group(label: "\(start + 1)–\(end)", rows: rows[start..<end])
    }
  }
}
