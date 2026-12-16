import Foundation
import TeapotCore

/// Fictional Tea Shop data and resolvers for the three sample schemas
/// (`teashop.graphqls`, `catalog.subgraph.graphqls`, `reviews.subgraph.graphqls`).
public final class TeaShopData: @unchecked Sendable {
    private let lock = NSLock()
    private var orders: [SpecValue]
    private var nextOrder = 2

    public init() {
        orders = [Self.order(id: "o-1", status: "PLACED", items: [("t-1", 200), ("t-4", 100)], createdAt: "2026-04-18T09:30:00Z")]
    }

    // MARK: Data

    static func obj(_ pairs: [(String, SpecValue)]) -> SpecValue { .object(pairs.map { SpecMember($0.0, $0.1) }) }

    static let reviews: [String: [SpecValue]] = [
        "t-1": [
            obj([("__typename", .string("Review")), ("id", .string("r-1")), ("author", .string("Leaf Lover")), ("stars", .int(5)),
                 ("text", .string("Grassy and sweet, perfect at 70 °C.")), ("createdAt", .string("2026-03-02T08:15:00Z"))]),
            obj([("__typename", .string("Review")), ("id", .string("r-2")), ("author", .string("Kettle Fan")), ("stars", .int(4)),
                 ("text", .null), ("createdAt", .string("2026-03-09T17:40:00Z"))]),
        ],
        "t-2": [
            obj([("__typename", .string("Review")), ("id", .string("r-3")), ("author", .string("Morning Person")), ("stars", .int(5)),
                 ("text", .string("Malty, takes milk well.")), ("createdAt", .string("2026-02-11T07:05:00Z"))]),
        ],
        "t-4": [
            obj([("__typename", .string("Review")), ("id", .string("r-4")), ("author", .string("Quiet Cup")), ("stars", .int(3)),
                 ("text", .string("Delicate — maybe too delicate.")), ("createdAt", .string("2026-01-20T15:30:00Z"))]),
        ],
    ]

    static func tea(_ id: String, _ name: String, _ kind: String, _ country: String, _ region: String, _ elevation: Int?,
                    _ price: Int, _ inStock: Bool, _ temp: Int, _ steep: Int, _ grams: Double, sku: String) -> SpecValue {
        let r = reviews[id] ?? []
        let stars = r.compactMap { $0["stars"]?.int }
        let rating: SpecValue = stars.isEmpty ? .null : .double((Double(stars.reduce(0, +)) / Double(stars.count) * 10).rounded() / 10)
        return obj([
            ("__typename", .string("Tea")), ("id", .string(id)), ("sku", .string(sku)), ("name", .string(name)), ("kind", .string(kind)),
            ("origin", obj([("country", .string(country)), ("region", .string(region)), ("elevationMeters", elevation.map(SpecValue.int) ?? .null)])),
            ("priceCents", .int(price)), ("inStock", .bool(inStock)), ("steepSeconds", .int(steep)),
            ("brewGuide", obj([("temperatureCelsius", .int(temp)), ("steepSeconds", .int(steep)), ("grams", .double(grams))])),
            ("reviews", .array(r)), ("rating", rating), ("supplierCode", .string("SUP-\(id.uppercased())")),
        ])
    }

    public static let teas: [SpecValue] = [
        tea("t-1", "Morning Mist Sencha", "GREEN", "Japan", "Shizuoka", 300, 1850, true, 70, 60, 3, sku: "TS-SEN-01"),
        tea("t-2", "Copper Kettle Assam", "BLACK", "India", "Assam", nil, 1200, true, 95, 180, 2.5, sku: "TS-ASM-02"),
        tea("t-3", "Cloud Ridge Oolong", "OOLONG", "Taiwan", "Alishan", 1400, 2600, false, 90, 120, 5, sku: "TS-OOL-03"),
        tea("t-4", "Silver Needle Moonlight", "WHITE", "China", "Fujian", 800, 3400, true, 80, 240, 4, sku: "TS-WHT-04"),
        tea("t-5", "Old Tree Pu-erh", "PUERH", "China", "Yunnan", 1600, 4200, true, 98, 20, 6, sku: "TS-PUE-05"),
        tea("t-6", "Garden Chamomile", "HERBAL", "Egypt", "Fayoum", nil, 900, true, 100, 300, 2, sku: "TS-HRB-06"),
    ]

    public static let accessories: [SpecValue] = [
        obj([("__typename", .string("Accessory")), ("id", .string("a-1")), ("name", .string("Cast Iron Kettle")), ("priceCents", .int(5900))]),
        obj([("__typename", .string("Accessory")), ("id", .string("a-2")), ("name", .string("Bamboo Tea Strainer")), ("priceCents", .int(700))]),
    ]

    public static let media: [SpecValue] = [
        obj([("__typename", .string("Video")), ("id", .string("m-1")), ("title", .string("Brewing sencha at 70 °C")), ("durationSeconds", .int(312))]),
        obj([("__typename", .string("Article")), ("id", .string("m-2")), ("title", .string("Why pu-erh ages")), ("words", .int(1840))]),
    ]

    static func teaByID(_ id: String) -> SpecValue? { teas.first { $0["id"]?.string == id } }

    static func order(id: String, status: String, items: [(String, Int)], createdAt: String) -> SpecValue {
        let lines = items.compactMap { item -> SpecValue? in
            guard let t = teaByID(item.0) else { return nil }
            return obj([("tea", t), ("grams", .int(item.1))])
        }
        let total = items.reduce(0) { $0 + (teaByID($1.0)?["priceCents"]?.int ?? 0) * $1.1 / 100 }
        return obj([("__typename", .string("Order")), ("id", .string(id)), ("status", .string(status)), ("items", .array(lines)),
                    ("totalCents", .int(total)), ("createdAt", .string(createdAt))])
    }

    func findOrder(_ id: String) -> SpecValue? { lock.withLock { orders.first { $0["id"]?.string == id } } }

    static func with(_ value: SpecValue, _ key: String, _ newValue: SpecValue) -> SpecValue {
        guard case .object(var m) = value else { return value }
        if let i = m.firstIndex(where: { $0.key == key }) { m[i].value = newValue } else { m.append(SpecMember(key, newValue)) }
        return .object(m)
    }

    /// Status changes of an order for `orderStatusChanged` (PLACED → … → DELIVERED).
    public func statusEvents(orderID: String) -> [SpecValue] {
        guard let o = findOrder(orderID) else { return [] }
        return ["PLACED", "BREWING", "READY", "DELIVERED"].map { Self.with(o, "status", .string($0)) }
    }

    // MARK: Resolvers

    static func badInput(_ message: String) -> GQLFieldError {
        GQLFieldError(message, extensions: obj([("code", .string("BAD_USER_INPUT"))]))
    }

    public func teaShopResolver() -> GQLExecutor.Resolver {
        { [self] info in
            switch (info.parentType, info.fieldName) {
            case ("Query", "teas"):
                var list = Self.teas
                if let f = info.argument("filter"), f != .null {
                    if let k = f["kind"]?.string { list = list.filter { $0["kind"]?.string == k } }
                    if let max = f["maxPriceCents"]?.int { list = list.filter { ($0["priceCents"]?.int ?? 0) <= max } }
                    if let s = f["inStock"]?.bool { list = list.filter { $0["inStock"]?.bool == s } }
                }
                return .array(Array(list.prefix(max(0, info.argument("first")?.int ?? 10))))
            case ("Query", "tea"):
                let by = info.argument("by")
                if let id = by?["id"]?.string ?? by?["id"]?.int.map(String.init) { return Self.teaByID(id) ?? .null }
                if let name = by?["name"]?.string { return Self.teas.first { $0["name"]?.string == name } ?? .null }
                return .null
            case ("Query", "node"):
                let id = info.argument("id")?.string ?? ""
                return Self.teaByID(id) ?? Self.accessories.first { $0["id"]?.string == id } ?? findOrder(id) ?? .null
            case ("Query", "search"):
                let text = (info.argument("text")?.string ?? "").lowercased()
                return .array((Self.teas + Self.accessories).filter { ($0["name"]?.string ?? "").lowercased().contains(text) })
            case ("Query", "order"):
                return findOrder(info.argument("id")?.string ?? "") ?? .null
            case ("Tea", "reviews"):
                let all = info.parent["reviews"]?.array ?? []
                return .array(Array(all.prefix(max(0, info.argument("first")?.int ?? 5))))
            case ("Order", "note"):
                throw GQLFieldError("Not authorized to read the order note: missing scope orders:notes",
                                    extensions: Self.obj([("code", .string("FORBIDDEN")), ("scope", .string("orders:notes"))]))
            case ("Mutation", "placeOrder"):
                let items = info.argument("input")?["items"]?.array ?? []
                guard !items.isEmpty else { throw Self.badInput("An order needs at least one item.") }
                var lines: [(String, Int)] = []
                for item in items {
                    let id = item["teaId"]?.string ?? item["teaId"]?.int.map(String.init) ?? ""
                    guard Self.teaByID(id) != nil else { throw Self.badInput("Unknown tea \"\(id)\".") }
                    lines.append((id, item["grams"]?.int ?? 100))
                }
                return lock.withLock {
                    let o = Self.order(id: "o-\(nextOrder)", status: "PLACED", items: lines, createdAt: "2026-04-18T10:00:00Z")
                    nextOrder += 1
                    orders.append(o)
                    return o
                }
            case ("Mutation", "cancelOrder"):
                let id = info.argument("id")?.string ?? ""
                return lock.withLock {
                    guard let i = orders.firstIndex(where: { $0["id"]?.string == id }) else { return .null }
                    orders[i] = Self.with(orders[i], "status", .string("CANCELLED"))
                    return orders[i]
                }
            case ("Subscription", _):
                // Events are root values supplied by the WebSocket server; over HTTP return the current state.
                if info.parent[info.fieldName] != nil { return nil }
                return findOrder(info.argument("orderId")?.string ?? "") ?? .null
            default:
                return nil
            }
        }
    }

    public func catalogResolver(sdl: String) -> GQLExecutor.Resolver {
        { info in
            switch (info.parentType, info.fieldName) {
            case ("Query", "teas"):
                return .array(Array(Self.teas.filter { $0["kind"]?.string != "HERBAL" }.prefix(info.argument("first")?.int ?? 10)))
            case ("Query", "tea"):
                return Self.teaByID(info.argument("id")?.string ?? "") ?? .null
            case ("Query", "media"):
                return .array(Self.media)
            case ("Query", "_service"):
                return Self.obj([("sdl", .string(sdl))])
            case ("Query", "_entities"):
                return .array((info.argument("representations")?.array ?? []).map { rep in
                    let id = rep["id"]?.string ?? ""
                    switch rep["__typename"]?.string {
                    case "Tea": return Self.teaByID(id) ?? .null
                    case "Video", "Article", "Media": return Self.media.first { $0["id"]?.string == id } ?? .null
                    default: return .null
                    }
                })
            default:
                return nil
            }
        }
    }

    public func reviewsResolver(sdl: String) -> GQLExecutor.Resolver {
        { info in
            func reviewObject(_ r: SpecValue, teaID: String) -> SpecValue {
                Self.obj([("__typename", .string("Review")), ("id", r["id"] ?? .null), ("stars", r["stars"] ?? .int(0)), ("text", r["text"] ?? .null),
                          ("author", Self.obj([("__typename", .string("Customer")), ("id", .string("c-" + (r["id"]?.string ?? ""))),
                                               ("displayName", r["author"] ?? .null)])),
                          ("tea", Self.obj([("__typename", .string("Tea")), ("id", .string(teaID))]))])
            }
            func teaEntity(_ rep: SpecValue) -> SpecValue {
                let id = rep["id"]?.string ?? ""
                let reviews = (Self.reviews[id] ?? []).map { reviewObject($0, teaID: id) }
                var pairs: [(String, SpecValue)] = [("__typename", .string("Tea")), ("id", .string(id)), ("reviews", .array(reviews)),
                                                    ("rating", Self.teaByID(id)?["rating"] ?? .null)]
                // @requires(fields: "name priceCents") — only present when the router sends them.
                if let name = rep["name"]?.string, let price = rep["priceCents"]?.int {
                    pairs.append(("blurb", .string("\(name) — from \(String(format: "%.2f", Double(price) / 100)) per 100 g")))
                }
                return Self.obj(pairs)
            }
            switch (info.parentType, info.fieldName) {
            case ("Query", "latestReviews"):
                let all = Self.reviews.sorted { $0.key < $1.key }.flatMap { k, v in v.map { reviewObject($0, teaID: k) } }
                return .array(Array(all.prefix(info.argument("first")?.int ?? 3)))
            case ("Query", "_service"):
                return Self.obj([("sdl", .string(sdl))])
            case ("Query", "_entities"):
                return .array((info.argument("representations")?.array ?? []).map { rep in
                    switch rep["__typename"]?.string {
                    case "Tea": return teaEntity(rep)
                    case "Media": return Self.obj([("__typename", .string("Media")), ("id", rep["id"] ?? .null), ("reviews", .array([]))])
                    case "Review":
                        let id = rep["id"]?.string ?? ""
                        for (teaID, list) in Self.reviews { if let r = list.first(where: { $0["id"]?.string == id }) { return reviewObject(r, teaID: teaID) } }
                        return .null
                    default: return .null
                    }
                })
            default:
                return nil
            }
        }
    }
}
