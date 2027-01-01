import Foundation
import yyjson

/// Most keys differ within eight bytes. Compare those bytes as an unsigned
/// big-endian word, padding short keys with zeros without reading past them.
@inline(__always)
private func keyPrefix(_ bytes: UnsafePointer<CChar>, _ count: Int) -> UInt64 {
    var word: UInt64 = 0
    memcpy(&word, bytes, min(8, count))
    return UInt64(bigEndian: word)
}

/// A prefix tie includes keys that differ only by trailing NULs. Use the
/// complete byte lengths so embedded NULs never shorten the comparison.
@inline(__always)
private func suffixLess(_ a: UnsafePointer<CChar>, _ left: Int, _ b: UnsafePointer<CChar>, _ right: Int) -> Bool {
    let common = min(left, right)
    if common > 8 {
        let order = memcmp(a + 8, b + 8, common - 8)
        if order != 0 { return order < 0 }
    }
    return left < right
}

/// Codable builds a mutable tree. Relink only objects whose keys are out of order.
/// Walk each array in place so large numeric matrices never queue all their rows.
func sortObjectKeys(_ node: UnsafeMutablePointer<yyjson_mut_val>) {
    typealias Node = UnsafeMutablePointer<yyjson_mut_val>
    typealias Entry = (name: Node, value: Node, prefix: UInt64)
    if yyjson_mut_is_arr(node) {
        var cursor = yyjson_mut_arr_iter_with(node)
        while let child = yyjson_mut_arr_iter_next(&cursor) {
            if yyjson_mut_is_ctn(child) { sortObjectKeys(child) }
        }
        return
    }

    let count = yyjson_mut_obj_size(node)
    guard count > 0 else { return }
    withUnsafeTemporaryAllocation(of: Entry.self, capacity: count) { storage in
        var entries = storage
        var cursor = yyjson_mut_obj_iter_with(node)
        for i in entries.indices {
            let key = yyjson_mut_obj_iter_next(&cursor)!
            let child = yyjson_mut_obj_iter_get_val(key)!
            if yyjson_mut_is_ctn(child) { sortObjectKeys(child) }
            entries[i] = (key, child, keyPrefix(yyjson_mut_get_str(key)!, yyjson_mut_get_len(key)))
        }
        func less(_ a: Entry, _ b: Entry) -> Bool {
            if a.prefix != b.prefix { return a.prefix < b.prefix }
            return suffixLess(yyjson_mut_get_str(a.name)!, yyjson_mut_get_len(a.name),
                              yyjson_mut_get_str(b.name)!, yyjson_mut_get_len(b.name))
        }
        for i in 1..<count where less(entries[i], entries[i - 1]) {
            entries.sort(by: less)
            yyjson_mut_obj_clear(node)
            for entry in entries { yyjson_mut_obj_add(node, entry.name, entry.value) }
            break
        }
    }
}

private typealias Node = UnsafeMutablePointer<yyjson_val>

private struct Member {
    let key: Node
    let prefix: UInt64

    init(_ key: Node) {
        self.key = key
        prefix = keyPrefix(yyjson_get_str(key)!, yyjson_get_len(key))
    }

    static func less(_ a: Member, _ b: Member) -> Bool {
        if a.prefix != b.prefix { return a.prefix < b.prefix }
        return suffixLess(yyjson_get_str(a.key)!, yyjson_get_len(a.key),
                          yyjson_get_str(b.key)!, yyjson_get_len(b.key))
    }
}

/// yyjson stores each immutable subtree as a contiguous run of nodes. Container
/// offsets are relative and string payloads point into the owning document.
/// Moving whole member runs preserves offsets and borrows the original strings.
/// The caller keeps the document alive until the synchronous write completes.
func withSortedKeys<R>(
    _ root: UnsafeMutablePointer<yyjson_val>,
    _ write: (UnsafeMutablePointer<yyjson_val>) throws -> R
) rethrows -> R {
    let end = unsafe_yyjson_get_next(root)!
    var output: Node?
    defer { output?.deallocate() }
    var pending: [(start: Node, end: Node, destination: Int)] = []
    var start = root
    var limit = end
    var destination = 0
    while true {
        var cursor = start
        while cursor < limit {
            let object = cursor
            cursor += 1
            let count = yyjson_obj_size(object)
            guard count > 1 else { continue }

            // Already ordered objects stay in the current run. Scan their
            // descendants as well, since nested objects may still need sorting.
            var iter = yyjson_obj_iter_with(object)
            var previous = Member(yyjson_obj_iter_next(&iter)!)
            var ordered = true
            while let key = yyjson_obj_iter_next(&iter) {
                let member = Member(key)
                if Member.less(member, previous) { ordered = false; break }
                previous = member
            }
            if ordered { continue }

            if output == nil { output = Node.allocate(capacity: end - root) }
            let target = output!
            // Copy the unchanged prefix through the object header. Only
            // nonempty child containers need another scan for unordered keys.
            (target + destination).initialize(from: start, count: cursor - start)
            destination += cursor - start
            withUnsafeTemporaryAllocation(of: Member.self, capacity: count) { storage in
                var keys = storage
                var iter = yyjson_obj_iter_with(object)
                for i in keys.indices { keys[i] = Member(yyjson_obj_iter_next(&iter)!) }
                keys.sort(by: Member.less)
                for member in keys {
                    let key = member.key
                    let after = unsafe_yyjson_get_next(key + 1)!
                    if after == key + 2 {
                        (target + destination).initialize(from: key, count: 2)
                    } else {
                        pending.append((key, after, destination))
                    }
                    destination += after - key
                }
            }
            cursor = unsafe_yyjson_get_next(object)!
            start = cursor
        }
        guard let output else { return try write(root) }
        (output + destination).initialize(from: start, count: limit - start)
        guard let next = pending.popLast() else { return try write(output) }
        (start, limit, destination) = next
    }
}
