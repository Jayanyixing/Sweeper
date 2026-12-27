import Foundation

struct ChatArgs: Codable, Sendable {
    var query: String?
    var phase: String?
    var min_bytes: Int64?
    var limit: Int?
    var offset: Int?
    var action: String?
    var project_ids: [String]?
    var all_closed: Bool?
    var keep_ids: [String]?
    var batch_ids: [String]?
    var project_id: String?
    var product: String?
    var plan_id: String?
}
