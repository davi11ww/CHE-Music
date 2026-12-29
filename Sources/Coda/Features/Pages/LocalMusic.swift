import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Songs the user imported from files: copied into the app, metadata
/// (title/artist/album/cover) read from the file, playable offline.
struct LocalSong: Codable, Identifiable, Hashable {
    /// Negative id, so it never collides with platform song ids.
    let id: Int
    var fileName: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var coverFileName: String?
}

@MainActor
final class LocalMusicStore: ObservableObject {
    static let shared = LocalMusicStore()
    @Published private(set) var songs: [LocalSong] = []

    private var directory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("LocalMusic", isDirectory: true)
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    private init() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([LocalSong].self, from: data) {
            songs = decoded.filter {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.fileName).path)
            }
        }
    }

    func fileURL(forTrackID id: Int) -> URL? {
        guard let song = songs.first(where: { $0.id == id }) else { return nil }
        let url = directory.appendingPathComponent(song.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func coverURL(for song: LocalSong) -> URL? {
        song.coverFileName.map { directory.appendingPathComponent($0) }
    }

    func importFiles(_ urls: [URL]) async -> Int {
        var imported = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
            let stamp = Int(Date().timeIntervalSince1970 * 1000) + imported
            let fileName = "\(stamp).\(ext)"
            let destination = directory.appendingPathComponent(fileName)
            do {
                try FileManager.default.copyItem(at: url, to: destination)
            } catch { continue }
            let asset = AVURLAsset(url: destination)
            var title = url.deletingPathExtension().lastPathComponent
            var artist = "未知艺人"
            var album = ""
            var coverFileName: String?
            if let items = try? await asset.load(.commonMetadata) {
                for item in items {
                    guard let key = item.commonKey else { continue }
                    switch key {
                    case .commonKeyTitle:
                        if let value = try? await item.load(.stringValue), !value.isEmpty { title = value }
                    case .commonKeyArtist:
                        if let value = try? await item.load(.stringValue), !value.isEmpty { artist = value }
                    case .commonKeyAlbumName:
                        if let value = try? await item.load(.stringValue) { album = value }
                    case .commonKeyArtwork:
                        if let data = try? await item.load(.dataValue), !data.isEmpty {
                            let name = "\(stamp)-cover.jpg"
                            if (try? data.write(to: directory.appendingPathComponent(name))) != nil {
                                coverFileName = name
                            }
                        }
                    default: break
                    }
                }
            }
            let duration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
            songs.append(LocalSong(id: -stamp, fileName: fileName, title: title,
                                   artist: artist, album: album,
                                   duration: duration.isFinite ? duration : 0,
                                   coverFileName: coverFileName))
            imported += 1
        }
        if imported > 0 { save() }
        return imported
    }

    func delete(_ song: LocalSong) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(song.fileName))
        if let cover = song.coverFileName {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(cover))
        }
        songs.removeAll { $0.id == song.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(songs) {
            try? data.write(to: indexURL)
        }
    }

    /// A playable Track for the player; the file itself is resolved by
    /// id in PlayerService before any network source is consulted.
    func track(for song: LocalSong) -> Track? {
        let cover = coverURL(for: song)?.absoluteString ?? ""
        let json: [String: Any] = [
            "id": song.id,
            "name": song.title,
            "ar": [["id": 0, "name": song.artist]],
            "al": ["id": 0, "name": song.album, "picUrl": cover],
            "dt": Int(song.duration * 1000),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(Track.self, from: data)
    }
}

struct LocalMusicView: View {
    @ObservedObject private var store = LocalMusicStore.shared
    @EnvironmentObject private var player: PlayerService
    @StateObject private var fileImporter = FilePicker()
    @State private var importing = false

    var body: some View {
        SettingsPageForm {
            Section {
                Button {
                    fileImporter.present([.audio, .mp3, .mpeg4Audio, .wav, .aiff],
                                         asCopy: true, allowsMultipleSelection: true) { result in
                        guard case .success(let urls) = result, !urls.isEmpty else { return }
                        importing = true
                        Task {
                            let count = await store.importFiles(urls)
                            importing = false
                            ToastCenter.shared.show(count > 0 ? "已导入 \(count) 首本地歌曲" : "导入失败")
                        }
                    }
                } label: {
                    Label(importing ? "正在导入…" : "导入本地歌曲", systemImage: "square.and.arrow.down")
                }
                .disabled(importing)
            } footer: {
                Text("从文件导入音频到本地曲库，可离线播放；歌名、歌手与封面从文件元数据读取。")
            }
            Section("本地歌曲（\(store.songs.count)）") {
                if store.songs.isEmpty {
                    Text("还没有本地歌曲").foregroundStyle(.secondary)
                }
                ForEach(store.songs) { song in
                    Button { play(song) } label: {
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: store.coverURL(for: song))
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).lineLimit(1)
                                Text(song.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) { store.delete(song) }
                    }
                }
            }
        }
        .filePickerHost(fileImporter)
        .navigationTitle("本地歌曲")
    }

    private func play(_ song: LocalSong) {
        let tracks = store.songs.compactMap { store.track(for: $0) }
        guard let start = store.track(for: song) else { return }
        player.play(tracks: tracks, source: .none, startAt: start)
    }
}
