import Foundation

/// 二分诊断开关（build 194 起，卡死定位用）。
///
/// 每个开关控制一个 177 大批次引入的新表面，**默认全部关闭**：
/// 冷启动就是最保守的形态，用户在设置 → 诊断（二分）里逐个打开、
/// 每次打开后杀后台冷启动，哪个打开就卡死，嫌疑就是哪个。
/// 开关状态与启动分步都写进运行日志（设置 → 运行日志可导出）。
enum DiagFlags {
    private static func on(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: "diag.\(key)")
    }
    static var aurora: Bool { on("aurora") }
    static var coverWall: Bool { on("coverWall") }
    static var autoScroll: Bool { on("autoScroll") }
    static var picks: Bool { on("picks") }
    static var listeningAnim: Bool { on("listeningAnim") }
    static var homeLoad: Bool { on("homeLoad") }
    static var libraryLoad: Bool { on("libraryLoad") }
    static var exploreLoad: Bool { on("exploreLoad") }

    static var summary: String {
        "极光=\(aurora) 封面墙=\(coverWall) 自动滚动=\(autoScroll) 精选=\(picks) "
            + "听歌动画=\(listeningAnim) 首页加载=\(homeLoad) 音乐库加载=\(libraryLoad) 探索加载=\(exploreLoad)"
    }

    /// 启动分步打点：相对进程启动的毫秒数，写运行日志（异步落盘）。
    private static let start = Date()
    static func mark(_ step: String) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        RunLog.info(.performance, "[diag +\(ms)ms] \(step)")
    }
}
