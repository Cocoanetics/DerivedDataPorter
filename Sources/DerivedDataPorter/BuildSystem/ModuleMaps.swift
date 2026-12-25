import Foundation

/// The explicit module maps of the module step: what driver runs found in them, and the maps of
/// further targets made from that without running the driver.
extension ModuleRelocator {
    /// The explicit module map that the old build left for a target.
    struct OldMap {
        let path: String
        let data: Data
        /// Its module paths, by module name and kind of path.
        let paths: [String: String]

        init(path: String, data: Data) {
            self.path = path
            self.data = data
            paths = modulePaths(in: data)
        }

        /// The paths of its precompiled Clang modules, by module name.
        var clangPaths: [String: String] {
            let kind = " clangModulePath"
            return paths.reduce(into: [:]) { result, entry in
                if entry.key.hasSuffix(kind) { result[String(entry.key.dropLast(kind.count))] = entry.value }
            }
        }
    }

    /// The module paths of an explicit module map, by module name and kind of path.
    static func modulePaths(in map: Data) -> [String: String] {
        var result: [String: String] = [:]
        for case let entry as [String: Any] in (try? JSONSerialization.jsonObject(with: map)) as? [Any] ?? [] {
            guard let name = entry["moduleName"] as? String else { continue }
            for (key, value) in entry where key.hasSuffix("Path") {
                // Foundation's strings hash a character at a time; the paths go into sets and
                // dictionaries of hundreds of targets.
                if var path = value as? String {
                    path.makeContiguousUTF8()
                    result[name + " " + key] = path
                }
            }
        }
        return result
    }

    /// Each path of the old map with the one the new map has in its place, where it has one.
    static func pathPairs(from old: Data, to new: Data) -> [(old: String, new: String)] {
        let newPaths = modulePaths(in: new)
        return modulePaths(in: old).compactMap { key, path in newPaths[key].map { (path, $0) } }
    }

    /// The paths at the new place of the module paths of old maps, as driver runs found them.
    struct KnownPaths {
        private var paths: [String: String] = [:]
        /// Paths that two runs gave different places. None of them is trusted.
        private var conflicting: Set<String> = []

        init(_ runs: [[(old: String, new: String)]]) {
            for (old, new) in runs.joined() where !conflicting.contains(old) {
                if let known = paths[old], known != new {
                    paths[old] = nil
                    conflicting.insert(old)
                } else {
                    paths[old] = new
                }
            }
        }

        subscript(old: String) -> String? { paths[old] }
    }

    /// The map the driver writes at the new place for a target whose old map is `old`: the old one
    /// with each module path in it replaced by its known new path, and the paths that changed. Nil
    /// if a path of the map is not known.
    static func derivedMap(from old: Data, known: KnownPaths) -> (map: Data, renames: [(old: String, new: String)])? {
        let oldPaths = modulePaths(in: old)
        var renames: [(old: String, new: String)] = []
        for path in Set(oldPaths.values) {
            guard let new = known[path] else { return nil }
            if new != path { renames.append((path, new)) }
        }
        // The driver writes the map as Foundation writes JSON. A path is replaced as a whole string.
        func literal(_ string: String) -> [UInt8]? {
            (try? JSONSerialization.data(withJSONObject: string, options: .fragmentsAllowed)).map { [UInt8]($0) }
        }
        var bytes = [UInt8](old)
        for rename in renames {
            guard let oldLiteral = literal(rename.old), let newLiteral = literal(rename.new) else { return nil }
            let replaced = bytes.replaceOccurrences(of: oldLiteral, resizingWith: newLiteral)
            guard replaced > 0 else { return nil }
        }
        let result = Data(bytes)
        let expected = oldPaths.mapValues { path in known[path] ?? path }
        guard modulePaths(in: result) == expected else { return nil }
        return (result, renames)
    }

    /// Which targets the driver plans: every one whose module job is needed or that has no old map,
    /// and then, one at a time, the target whose old map names the most paths that no chosen one
    /// names, until every path is named by one.
    static func drivenTargets(needingJob: [Bool], paths: [Set<String>?]) -> [Bool] {
        // The sets are subtracted from each other many times; numbers compare faster than paths.
        var numbers: [String: Int] = [:]
        let paths = paths.map { names in
            names.map { names in
                Set(
                    names.map { name in
                        if let number = numbers[name] { return number }
                        numbers[name] = numbers.count
                        return numbers.count - 1
                    })
            }
        }
        var driven = zip(needingJob, paths).map { needsJob, paths in needsJob || paths == nil }
        var named: Set<Int> = []
        for index in driven.indices where driven[index] { named.formUnion(paths[index] ?? []) }
        var open: [(index: Int, paths: Set<Int>)] = driven.indices.compactMap { index in
            guard !driven[index], let rest = paths[index]?.subtracting(named), !rest.isEmpty else { return nil }
            return (index, rest)
        }
        while let best = open.indices.max(by: { open[$0].paths.count < open[$1].paths.count }) {
            let chosen = open.remove(at: best)
            driven[chosen.index] = true
            open = open.compactMap { item in
                let rest = item.paths.subtracting(chosen.paths)
                return rest.isEmpty ? nil : (item.index, rest)
            }
        }
        return driven
    }
}
