import SwiftUI
import AppKit
import Photos
import OmniKit

/// Choose what of the Apple Photos library to index: the whole thing, or particular albums.
///
/// Deliberately shaped like the folder picker it sits next to - a list, a multiple selection, one
/// Add button - rather than like a photo browser. The unit Omni indexes is a source, not a picture,
/// and offering thumbnails here would suggest a per-photo choice that the index has no way to keep
/// (an album's membership changes; a hand-picked set of assets would silently rot).
struct PhotoSourcePicker: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var albums: [PhotoLibrary.Album] = []
    @State private var chosen: Set<String> = []
    @State private var wholeLibrary = true
    @State private var loading = true
    @State private var libraryCount = 0

    private var alreadyAdded: Set<String> { Set(model.photoSources.map(\.id)) }

    /// Is the whole library already a source? Then EVERY album is already covered - the model
    /// absorbs an album into the whole library on add (canonicalizePhotoSources), so offering one here
    /// would be an Add button that silently does nothing.
    private var libraryCovered: Bool { alreadyAdded.contains(PhotoLibrary.Source.allID) }

    /// Albums cannot be chosen while something already covers them - either the whole library is
    /// picked in this sheet, or it is already a source.
    private var albumsInert: Bool { wholeLibrary || libraryCovered }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        // Resizable rather than pinned: a library with fifty albums is a scroll-in-a-box at a
        // fixed height, and macOS sheets are expected to take a drag on their edge.
        .frame(minWidth: 460, idealWidth: 460, minHeight: 400, idealHeight: 480)
        .task { await load() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add Photos").font(.headline)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            VStack { ProgressView() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                Section {
                    Toggle(isOn: $wholeLibrary) {
                        row(title: PhotoLibrary.Source.all.shownTitle, count: libraryCount, symbol: "photo.on.rectangle.angled")
                    }
                    .disabled(alreadyAdded.contains(PhotoLibrary.Source.allID))
                }
                // Each section renders only if it HAS rows: a library with nothing but smart
                // albums was drawing an "Albums" header over empty space.
                let own = albums.filter { !$0.isSmart }
                if !own.isEmpty {
                    Section("Albums") { ForEach(own) { album in albumRow(album) } }
                }
                let smart = albums.filter(\.isSmart)
                if !smart.isEmpty {
                    Section("Smart Albums") { ForEach(smart) { album in albumRow(album) } }
                }
            }
            .listStyle(.inset)
        }
    }

    private func albumRow(_ album: PhotoLibrary.Album) -> some View {
        let added = libraryCovered || alreadyAdded.contains(album.id)
        return Toggle(isOn: Binding(
            get: { chosen.contains(album.id) || added },
            set: { on in if on { chosen.insert(album.id) } else { chosen.remove(album.id) } }
        )) {
            row(title: album.title, count: album.count,
                symbol: album.isSmart ? "sparkles.rectangle.stack" : "rectangle.stack")
        }
        // Redundant while the whole library covers them: dimmed rather than hidden, so the albums
        // that ARE there stay visible. The footer says why. Row by row: on the List it took the
        // library's own toggle with it, which starts on, so no album could ever be chosen.
        .disabled(added || albumsInert)
        .opacity(albumsInert ? 0.45 : 1)
    }

    private func row(title: String, count: Int, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(title).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
        }
    }

    private var footer: some View {
        HStack {
            Text(summary).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Add") { add() }
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdd)
        }
        .padding(16)
    }

    private var canAdd: Bool {
        if loading || libraryCovered { return false }
        if wholeLibrary { return true }
        return !chosen.subtracting(alreadyAdded).isEmpty
    }

    private var summary: String {
        if loading { return String(localized: "Reading your library\u{2026}", comment: "Add Photos sheet, footer: the Photos library's albums are being read") }
        if libraryCovered { return String(localized: "Library already indexed", comment: "Add Photos sheet, footer: the whole Photos library is already a source, nothing can be added") }
        if !model.photoKindsEnabled {
            return String(localized: "Images and Videos will be turned on", comment: "Add Photos sheet, footer: adding photos switches the Images and Videos file types back on in Settings > Files")
        }
        // Picking the whole library makes every album redundant - the same rule the model applies
        // when the sources are saved, said here so the greyed-out album list is not a mystery.
        if wholeLibrary {
            return albums.isEmpty
                ? String(localized: "\(libraryCount) photos and videos",
                         comment: "Plural. One: \"1 photo or video\". Add Photos sheet, footer: how many items the whole Photos library holds")
                : String(localized: "\(libraryCount) photos and videos, covering every album",
                         comment: "Plural. One: \"1 photo or video, covering every album\". Add Photos sheet, footer: how many items the whole Photos library holds; choosing it makes each album redundant")
        }
        let picked = chosen.subtracting(alreadyAdded)
        guard !picked.isEmpty else { return String(localized: "Nothing selected", comment: "Add Photos sheet, footer: no album is ticked") }
        let n = albums.filter { picked.contains($0.id) }.reduce(0) { $0 + $1.count }
        // Two counts, each with a plural of its own, so a key each, and a third that puts them in the language's order.
        let albumCount = String(localized: "\(picked.count) albums", comment: "Plural. One: \"1 album\". Add Photos sheet, footer: how many albums are ticked; it is followed by the number of items in them")
        let itemCount = String(localized: "\(n) items", comment: "Plural. One: \"1 item\". Add Photos sheet, footer: how many photos and videos the ticked albums hold; it follows the number of albums")
        return String(localized: "\(albumCount), \(itemCount)", comment: "Add Photos sheet, footer: the first placeholder is the number of ticked albums (\"2 albums\"), the second the number of items in them (\"340 items\")")
    }

    private func load() async {
        // Both fetches walk the whole library, so they run off the main actor - PHFetchResult.count
        // on a six-figure library is not free, and the sheet must come up drawn.
        let found = await Task.detached(priority: .userInitiated) {
            (albums: PhotoLibrary.albums(), total: PhotoLibrary.assetCount(.all))
        }.value
        albums = found.albums
        libraryCount = found.total
        // If the whole library is already indexed, the only thing left to add is nothing - start
        // the sheet on the album list instead of a disabled toggle.
        if alreadyAdded.contains(PhotoLibrary.Source.allID) { wholeLibrary = false }
        loading = false
    }

    private func add() {
        if wholeLibrary {
            model.addPhotoSources([.all])
        } else {
            let picked = chosen.subtracting(alreadyAdded)
            model.addPhotoSources(albums.filter { picked.contains($0.id) }
                .map { PhotoLibrary.Source(id: $0.id, title: $0.title) })
        }
        dismiss()
    }
}
