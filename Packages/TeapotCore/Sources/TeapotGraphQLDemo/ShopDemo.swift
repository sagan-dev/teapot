import CryptoKit
import Foundation
import Network
import TeapotCore

/// A fictional tea web shop under `/shop/*` for the recording demo (`samples/shop.http`):
///
/// 1. `POST /shop/api/login` (JSON e-mail + password) → a JWT-style `token` and a `shop_session` cookie
/// 2. `GET /shop/checkout` (HTML, needs the cookie) → `<meta name="csrf-token">` and a hidden `checkout_ref`
/// 3. `POST /shop/api/carts` → `{"id": "cart-…"}` + `Location`
/// 4. `POST /shop/api/carts/{cartId}/items`, 5. `PUT /shop/api/carts/{cartId}/address`
/// 6. `POST /shop/api/orders` (form: cart_id, checkout_ref) → `{"orderId": "ORD-…"}`
/// 7. `GET /shop/api/orders/{orderId}`
///
/// Every value is fresh per login and checked: a replayed token, cart or CSRF value fails.
public final class ShopDemo: @unchecked Sendable { // guarded by `lock`
    public static let email = "tea.lover@example.test"
    public static let password = "oolong-demo-pass"

    struct Session {
        var id: String
        var token: String
        var csrf: String?
        var checkoutRef: String?
        var carts: Set<String> = []
    }

    struct Cart {
        var session: String
        var items: [(lineID: String, sku: String, quantity: Int)] = []
        var address: [String: String]?
    }

    struct Order {
        var id: String
        var session: String
        var totalCents: Int
        var lines: Int
        var placedAt: Date
    }

    static let products: [(sku: String, name: String, cents: Int)] = [
        ("SENCHA-100", "Sencha, 100 g", 1200), ("GYOKURO-50", "Gyokuro, 50 g", 2400), ("EARLGREY-100", "Earl Grey, 100 g", 900),
    ]

    private let lock = NSLock()
    private var sessions: [String: Session] = [:] // session id → session
    private var carts: [String: Cart] = [:]
    private var orders: [String: Order] = [:]
    private let key = SymmetricKey(data: Data("tea-shop-demo-signing-key".utf8))

    public init() {}

    /// Orders placed so far (tests).
    public var orderCount: Int { lock.withLock { orders.count } }

    public struct Response {
        public var status: Int
        public var headers: [(String, String)]
        public var body: Data
    }

    // MARK: Routing

    public func handle(method: String, path: String, headers: [String: String], body: Data) -> Response {
        let json = ("Content-Type", "application/json")
        func ok(_ status: Int, _ object: Any, extra: [(String, String)] = []) -> Response {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return Response(status: status, headers: [json] + extra, body: data)
        }
        func error(_ status: Int, _ message: String) -> Response { ok(status, ["error": message]) }
        let parts = path.split(separator: "/").map(String.init) // ["shop", "api", …]

        switch (method, parts) {
        case ("GET", ["shop"]):
            let links = Self.products.map { "<li><a href=\"/shop/products/\($0.sku)\">\($0.name)</a></li>" }.joined()
            return Response(status: 200, headers: [("Content-Type", "text/html; charset=utf-8")],
                            body: Data("<!doctype html><html><head><title>Kettle &amp; Leaf</title></head><body><h1>Kettle &amp; Leaf</h1><ul>\(links)</ul></body></html>".utf8))
        case ("GET", ["shop", "api", "products"]):
            return ok(200, ["products": Self.products.map { ["sku": $0.sku, "name": $0.name, "priceCents": $0.cents] }])
        case ("POST", ["shop", "api", "login"]):
            let creds = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            guard creds["email"] as? String == Self.email, creds["password"] as? String == Self.password else {
                return error(401, "invalid e-mail or password")
            }
            let sid = Self.random(24)
            let token = makeToken(session: sid)
            lock.withLock { sessions[sid] = Session(id: sid, token: token) }
            return ok(200, ["token": token, "tokenType": "Bearer", "expiresIn": 3600,
                            "user": ["id": "u-1001", "name": "Tea Lover", "email": Self.email]],
                      extra: [("Set-Cookie", "shop_session=\(sid); Path=/shop; HttpOnly; SameSite=Lax")])
        case ("GET", ["shop", "checkout"]):
            guard let sid = cookieSession(headers) else {
                return Response(status: 401, headers: [("Content-Type", "text/html")], body: Data("<p>Please log in.</p>".utf8))
            }
            let csrf = Self.random(32)
            let ref = "chk_" + Self.random(12)
            lock.withLock {
                sessions[sid]?.csrf = csrf
                sessions[sid]?.checkoutRef = ref
            }
            let html = """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="csrf-token" content="\(csrf)"><title>Checkout</title></head>
            <body><form method="post" action="/shop/api/orders">
            <input type="hidden" name="checkout_ref" value="\(ref)">
            <select name="payment_method"><option value="test-card">Test card</option></select>
            <button>Place order</button></form></body></html>
            """
            return Response(status: 200, headers: [("Content-Type", "text/html; charset=utf-8")], body: Data(html.utf8))
        case ("POST", ["shop", "api", "carts"]):
            switch authorize(headers, csrf: true) {
            case .failure(let r): return r
            case .success(let sid):
                let id = "cart-" + Self.random(10)
                lock.withLock {
                    carts[id] = Cart(session: sid)
                    sessions[sid]?.carts.insert(id)
                }
                return ok(201, ["id": id, "items": [], "createdAt": Self.iso(Date())], extra: [("Location", "/shop/api/carts/\(id)")])
            }
        case ("POST", let p) where p.count == 5 && p[0...2] == ["shop", "api", "carts"] && p[4] == "items":
            switch authorize(headers, csrf: true) {
            case .failure(let r): return r
            case .success(let sid):
                let cartID = p[3]
                let item = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let sku = item["sku"] as? String ?? ""
                let quantity = item["quantity"] as? Int ?? 0
                guard Self.products.contains(where: { $0.sku == sku }), (1...20).contains(quantity) else { return error(422, "unknown sku or bad quantity") }
                let result: Response? = lock.withLock {
                    guard var cart = carts[cartID], cart.session == sid else { return nil }
                    cart.items.append(("ln-" + Self.random(6), sku, quantity))
                    carts[cartID] = cart
                    let lines = cart.items.map { ["lineId": $0.lineID, "sku": $0.sku, "quantity": $0.quantity] as [String: Any] }
                    return ok(200, ["cartId": cartID, "items": lines, "totalCents": total(cart)])
                }
                return result ?? error(404, "cart not found")
            }
        case ("PUT", let p) where p.count == 5 && p[0...2] == ["shop", "api", "carts"] && p[4] == "address":
            switch authorize(headers, csrf: true) {
            case .failure(let r): return r
            case .success(let sid):
                let cartID = p[3]
                let address = (try? JSONSerialization.jsonObject(with: body)) as? [String: String] ?? [:]
                guard let name = address["name"], !name.isEmpty, address["city"] != nil else { return error(422, "name and city are required") }
                let found: Bool = lock.withLock {
                    guard carts[cartID]?.session == sid else { return false }
                    carts[cartID]?.address = address
                    return true
                }
                return found ? ok(200, ["cartId": cartID, "shipping": address, "shippingCents": 495]) : error(404, "cart not found")
            }
        case ("POST", ["shop", "api", "orders"]):
            switch authorize(headers, csrf: true) {
            case .failure(let r): return r
            case .success(let sid):
                var form: [String: String] = [:]
                for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0) }
                    if kv.count == 2 { form[kv[0]] = kv[1] }
                }
                let cartID = form["cart_id"] ?? ""
                let result: Response = lock.withLock {
                    guard let session = sessions[sid], let ref = session.checkoutRef, form["checkout_ref"] == ref else {
                        return error(409, "checkout_ref does not match this session's checkout page")
                    }
                    guard let cart = carts[cartID], cart.session == sid else { return error(404, "cart not found") }
                    guard !cart.items.isEmpty, cart.address != nil else { return error(422, "the cart needs items and an address") }
                    guard form["payment_method"] == "test-card" else { return error(402, "only test payments are accepted by the demo shop") }
                    let id = "ORD-" + Self.random(8).uppercased()
                    let order = Order(id: id, session: sid, totalCents: total(cart) + 495, lines: cart.items.count, placedAt: Date())
                    orders[id] = order
                    carts[cartID] = nil
                    sessions[sid]?.checkoutRef = nil
                    return ok(201, ["orderId": id, "status": "placed", "totalCents": order.totalCents],
                              extra: [("Location", "/shop/api/orders/\(id)")])
                }
                return result
            }
        case ("GET", let p) where p.count == 4 && p[0...2] == ["shop", "api", "orders"]:
            switch authorize(headers, csrf: false) {
            case .failure(let r): return r
            case .success(let sid):
                let order: Order? = lock.withLock { orders[p[3]].flatMap { $0.session == sid ? $0 : nil } }
                guard let order else { return error(404, "order not found") }
                return ok(200, ["orderId": order.id, "status": "placed", "totalCents": order.totalCents, "lines": order.lines,
                                "placedAt": Self.iso(order.placedAt)])
            }
        default:
            return error(404, "not found")
        }
    }

    // MARK: Checks

    private func cookieSession(_ headers: [String: String]) -> String? {
        let cookie = headers["cookie"] ?? ""
        for pair in cookie.split(separator: ";") {
            let kv = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2, kv[0] == "shop_session", lock.withLock({ sessions[kv[1]] != nil }) { return kv[1] }
        }
        return nil
    }

    private enum Auth { case success(String), failure(Response) }

    /// Bearer token of a live session, the same session's cookie and (for writes) its CSRF token.
    private func authorize(_ headers: [String: String], csrf: Bool) -> Auth {
        func fail(_ status: Int, _ message: String) -> Auth {
            .failure(Response(status: status, headers: [("Content-Type", "application/json")],
                              body: Data("{\"error\":\(Self.quote(message))}".utf8)))
        }
        let auth = headers["authorization"] ?? ""
        guard auth.hasPrefix("Bearer ") else { return fail(401, "missing bearer token") }
        let token = String(auth.dropFirst(7))
        guard verify(token), let session = lock.withLock({ sessions.values.first { $0.token == token } }) else {
            return fail(401, "unknown or expired token")
        }
        guard cookieSession(headers) == session.id else { return fail(401, "the shop_session cookie does not belong to this token") }
        if csrf {
            guard let expected = session.csrf, headers["x-csrf-token"] == expected else { return fail(403, "CSRF token missing or stale") }
        }
        return .success(session.id)
    }

    private func total(_ cart: Cart) -> Int {
        cart.items.reduce(0) { sum, line in sum + (Self.products.first { $0.sku == line.sku }?.cents ?? 0) * line.quantity }
    }

    // MARK: Tokens

    private func makeToken(session: String) -> String {
        let now = Int(Date().timeIntervalSince1970)
        let header = Self.b64(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let payload = Self.b64(Data("{\"sub\":\"u-1001\",\"sid\":\"\(session)\",\"iat\":\(now),\"exp\":\(now + 3600),\"jti\":\"\(Self.random(12))\"}".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(header).\(payload)".utf8), using: key)
        return "\(header).\(payload).\(Self.b64(Data(mac)))"
    }

    private func verify(_ token: String) -> Bool {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return false }
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(parts[0]).\(parts[1])".utf8), using: key)
        return Self.b64(Data(mac)) == parts[2]
    }

    static func b64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func random(_ n: Int) -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyz23456789")
        return String((0..<n).map { _ in alphabet.randomElement()! })
    }

    static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

    static func quote(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }
}

extension GraphQLDemoServer {
    func shopRoute(_ conn: NWConnection, _ req: HTTPRequest, path: String) {
        let r = shop.handle(method: req.method, path: path, headers: req.headers, body: req.body)
        var head = "HTTP/1.1 \(r.status) \(Self.reasonPhrase(r.status))\r\n"
        for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(r.body.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + r.body, completion: .contentProcessed { _ in conn.cancel() })
    }
}
