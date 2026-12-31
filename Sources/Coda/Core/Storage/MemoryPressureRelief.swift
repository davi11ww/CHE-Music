import Foundation

/// Memory-warning relief on iOS. Drops only rebuildable visual caches:
/// decoded image memory cache, album/detail blurred artwork, cover-wall
/// bitmaps, aurora/KTV soft-glow textures and palette tuples.
///
/// Explicitly NOT touched: downloads, offline audio, favorites, playlists,
/// listening history, local files, account/login cookies, queued playback,
/// cached API JSON or any user data. Everything dropped here is re-created
/// on demand from disk or the network with no user-visible loss of content.
@MainActor
public enum MemoryPressureRelief {
    public static func handle() {
        ImageCache.shared.trimMemory()
        ArtworkPalette.trimMemory()
        trimHomeAmbientImageCaches()
        #if os(iOS)
        trimKTVFluidTextureCache()
        #endif
        Task { await DetailArtworkProvider.shared.trimMemory() }
        RunLog.info(.performance,
                    "内存警告：已清可重建缓存（图片内存缓存/封面墙位图/专辑背景图/极光与KTV柔光纹理/取色表），用户数据未清")
    }
}
