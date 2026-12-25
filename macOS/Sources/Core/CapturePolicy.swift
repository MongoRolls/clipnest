import Foundation

package struct CapturePolicy {
    package struct Decision: Equatable {
        package let skip: Bool
        package let sourceApp: String?
    }

    private let ownBundleID: String?
    package private(set) var paused = false, ignoredBundleIDs = Set<String>()
    private var skipThrough: Int?, frontmost: String?, observed: (seq: Int, bundleID: String?)?

    package init(ownBundleID: String? = nil) { self.ownBundleID = ownBundleID }
    package mutating func updateFrontmost(_ bundleID: String?) { frontmost = bundleID }
    package mutating func skip(_ seq: Int) { skipThrough = max(skipThrough ?? seq, seq) }

    package mutating func updatePolicy(paused: Bool, ignoredBundleIDs: Set<String>, frontmostBundleID: String? = nil, sequence: Int) {
        if let frontmostBundleID { frontmost = frontmostBundleID }
        // 恢复时同样标记当前版本，避免补录暂停期间复制的内容。
        if self.paused || paused || frontmost.map({ self.ignoredBundleIDs.contains($0) || ignoredBundleIDs.contains($0) }) == true {
            skip(sequence)
        }
        (self.paused, self.ignoredBundleIDs) = (paused, ignoredBundleIDs)
    }

    package mutating func observeSource(_ bundleID: String?, sequence: Int) {
        if let bundleID { frontmost = bundleID }
        if observed?.seq != sequence { observed = (sequence, bundleID) }
        if paused || bundleID.map(ignoredBundleIDs.contains) == true { skip(sequence) }
    }

    package mutating func decision(for sequence: Int) -> Decision {
        if paused || frontmost.map(ignoredBundleIDs.contains) == true { skip(sequence) }
        let src = observed?.seq == sequence ? observed?.bundleID : frontmost
        return Decision(skip: skipThrough.map { sequence <= $0 } ?? false, sourceApp: src == ownBundleID ? nil : src)
    }
}
