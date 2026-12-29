import Foundation

/// 布局项（预留文件夹结构，方便阶段 2 无缝接入拖拽建文件夹）
enum LayoutEntry: Codable, Equatable {
    case app(String) // app id
    case folder(id: String, name: String, appIDs: [String])

    enum CodingKeys: String, CodingKey {
        case type, appID, id, name, appIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "folder":
            let id = try c.decode(String.self, forKey: .id)
            let name = try c.decode(String.self, forKey: .name)
            let appIDs = try c.decode([String].self, forKey: .appIDs)
            self = .folder(id: id, name: name, appIDs: appIDs)
        default:
            let appID = try c.decode(String.self, forKey: .appID)
            self = .app(appID)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .app(let appID):
            try c.encode("app", forKey: .type)
            try c.encode(appID, forKey: .appID)
        case .folder(let id, let name, let appIDs):
            try c.encode("folder", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(name, forKey: .name)
            try c.encode(appIDs, forKey: .appIDs)
        }
    }
}

/// 用户自由合并创建的文件夹
struct UserFolder: Codable, Equatable {
    var id: String
    var name: String
    var appIDs: [String]
}

/// 持久化布局、隐藏列表与启动次数
struct LaunchLayout: Codable, Equatable {
    var pages: [[LayoutEntry]] = []
    var hiddenAppIDs: Set<String> = []
    var launchCounts: [String: Int] = [:]
    /// 用户拖进预置文件夹的应用 id（文件夹名 → id 列表）
    var folderCustom: [String: [String]]? = nil
    /// 用户从预置文件夹拖出来的预置应用 id（文件夹名 → id 列表）
    var folderRemoved: [String: [String]]? = nil
    /// 用户自由合并新建的文件夹列表
    var userFolders: [UserFolder]? = nil
    /// 文件夹自定义重命名（folder.id → 新名称，支持预置与新建文件夹）
    var folderRenames: [String: String]? = nil
    /// 文件夹内部图标排序（folder.id → appID 顺序，支持预置文件夹内部重排）
    var folderItemOrders: [String: [String]]? = nil
    /// 用户拖拽调整后的自定义顺序（应用/文件夹 id 列表）
    var appOrder: [String]? = nil
}
