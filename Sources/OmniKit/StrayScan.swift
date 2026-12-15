import Foundation

/// ROWS OUTSIDE EVERY FOLDER THE INDEX IS FOR (issue #34).
///
/// Every file the index holds is under a folder the user chose, the clipboard history or the
/// screenshots - or it is a Photos item, whose key is no path. Nothing checked that, and no pass
/// looks outside its own folders, so a row that got in from elsewhere stayed searchable and served
/// for good: the target of a symlink inside a folder (walked under its own path until 2026-12-14),
/// the files of a folder removed while its events waited (until 2026-11-06). A real index of
/// 2.7M files held 18 of them, three months old, from a folder that was never a source.
///
/// The open path asks for them (`VectorStore.strays`) and removes them. The scan walks the
/// directory table in path order and skips a whole tree at a time, so it costs a probe per covered
/// folder and one per stray folder, not one per directory: `verdict` is the rule for one step, kept
/// apart from the SQL so that it can be tested, and proved (Proofs/Omni/StrayScan.lean), by itself.
enum StrayScan {
    /// What the directory the scan met is.
    enum Verdict: Equatable {
        /// At or under a covered folder: it stays.
        case covered
        /// Outside every covered folder, and so is everything at or under this folder - the
        /// shallowest one above the directory that holds no covered folder. All of it goes. Named
        /// again by the next directory under it when the first was the folder itself.
        case folder(String)
        /// Outside every covered folder, but above one: only the files directly in it go.
        case filesIn(String)
    }

    /// Where the scan goes on: the first directory past `from`, `from` itself included or not.
    struct Resume: Equatable {
        var from: String
        var inclusive: Bool
    }

    /// `dir` is an absolute path as the directory table stores it; `covered` are the folders whose
    /// rows are the index's own. A folder covers itself and what is under it (`RootScope.covers`).
    static func verdict(_ dir: String, covered: [String]) -> (verdict: Verdict, resume: Resume) {
        if let c = covered.first(where: { RootScope.covers($0, dir) }) {
            // Past the folder's whole tree where the directory is spelled as the folder is: every
            // path under `c` is `c/...`, and '0' is the byte after '/'. `c` itself, or a spelling
            // of it that is equal and not identical (another normal form), is passed one at a
            // time: "c (old)" and "c.bak" sort between `c` and `c/` and are no part of it.
            let base = c.hasSuffix("/") ? String(c.dropLast()) : c
            if !base.isEmpty, dir.utf8.starts(with: (base + "/").utf8) {
                return (.covered, Resume(from: base + "0", inclusive: true))
            }
            return (.covered, Resume(from: dir, inclusive: false))
        }
        // The directory's own prefixes, shallowest first, cut at its own bytes.
        let bytes = dir.utf8
        var i = bytes.index(after: bytes.startIndex)
        while i <= bytes.endIndex {
            let end = bytes[i...].firstIndex(of: UInt8(ascii: "/")) ?? bytes.endIndex
            let at = String(dir[..<end])
            if at.utf8.count > 1, !covered.contains(where: { RootScope.covers(at, $0) }) {
                // As for a covered folder: past the tree from inside it, one directory on from the
                // folder's own row. From `at` straight to `at0` passed over "at (old)", "at-2" and
                // "at.bak", which sort between `at` and `at/` and are other folders (found by the
                // generated trees of SymlinkScopeTests; the first version did this). So a stray
                // folder with a row of its own is named twice, by that row and by the first one
                // under it: the caller keeps one.
                return (.folder(at), end == bytes.endIndex ? Resume(from: dir, inclusive: false)
                                                           : Resume(from: at + "0", inclusive: true))
            }
            if end == bytes.endIndex { break }
            i = bytes.index(after: end)
        }
        return (.filesIn(dir), Resume(from: dir, inclusive: false))
    }
}
