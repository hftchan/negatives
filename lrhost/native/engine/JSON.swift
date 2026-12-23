import Foundation
/// JSON that keeps the order of its keys and never confuses true with 1.
enum J { case null, bool(Bool), num(Double), str(String), arr([J]), obj(Obj) }
struct Obj { private(set) var keys: [String] = []; private var d: [String: J] = [:]
  init() {}
  subscript(k: String) -> J? { get { d[k] } set { if let v = newValue { if d.updateValue(v, forKey: k) == nil { keys.append(k) } } else if d.removeValue(forKey: k) != nil { keys.removeAll { $0 == k } } } }
  var isEmpty: Bool { keys.isEmpty }; mutating func merge(_ o: Obj) { for k in o.keys { self[k] = o[k] } } }
extension J: ExpressibleByStringLiteral, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
  init(stringLiteral v: String) { self = .str(v) }; init(floatLiteral v: Double) { self = .num(v) }; init(integerLiteral v: Int) { self = .num(Double(v)) }; init(booleanLiteral v: Bool) { self = .bool(v) }
  init(_ v: Int) { self = .num(Double(v)) }
  subscript(k: String) -> J { if case .obj(let o) = self { return o[k] ?? .null } else { return .null } }
  subscript(i: Int) -> J { if case .arr(let a) = self, i >= 0, i < a.count { return a[i] } else { return .null } }
  var string: String? { if case .str(let s) = self { return s } else { return nil } }; var number: Double? { if case .num(let n) = self { return n } else { return nil } }; var int: Int? { number.map { Int($0) } }; var bool: Bool { if case .bool(let b) = self { return b } else { return false } }
  var array: [J]? { if case .arr(let a) = self { return a } else { return nil } }; var object: Obj? { if case .obj(let o) = self { return o } else { return nil } }; var isNull: Bool { if case .null = self { return true } else { return false } }
  /// a number the way JavaScript writes it
  static func fmt(_ v: Double) -> String { !v.isFinite ? "0" : v == v.rounded() && abs(v) < 1e15 ? String(Int64(v)) : "\(v)" }
  static func quote(_ s: String) -> String { var o = "\""; for u in s.unicodeScalars { switch u { case "\"": o += "\\\""; case "\\": o += "\\\\"; case "\n": o += "\\n"; default: if u.value < 32 { o += String(format: "\\u%04x", u.value) } else { o.unicodeScalars.append(u) } } }; return o + "\"" }
  var text: String { switch self { case .null: return "null"; case .bool(let b): return b ? "true" : "false"; case .num(let n): return J.fmt(n); case .str(let s): return J.quote(s); case .arr(let a): return "[" + a.map(\.text).joined(separator: ",") + "]"; case .obj(let o): return "{" + o.keys.map { J.quote($0) + ":" + o[$0]!.text }.joined(separator: ",") + "}" } }
  /// the same value as Lua source
  var lua: String { switch self { case .null: return "nil"; case .bool(let b): return b ? "true" : "false"; case .num(let n): return J.fmt(n); case .str(let s): return J.luaString(s); case .arr(let a): return "{" + a.map(\.lua).joined(separator: ",") + "}"; case .obj(let o): return "{" + o.keys.map { "[" + J.luaString($0) + "]=" + o[$0]!.lua }.joined(separator: ",") + "}" } }
  static func luaString(_ s: String) -> String { var o = "\""; for b in s.utf8 { if b > 31 && b < 127 && b != 34 && b != 92 { o.unicodeScalars.append(UnicodeScalar(b)) } else { o += String(format: "\\%03d", b) } }; return o + "\"" }
  init(parse s: String) throws { try self.init(parse: Data(s.utf8)) }
  init(parse d: Data) throws { self = try d.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> J in var p = Parser(b: b.bindMemory(to: UInt8.self)); return try p.top() } }
  private struct Parser { let b: UnsafeBufferPointer<UInt8>; var i = 0; struct Bad: Error {}
    init(b: UnsafeBufferPointer<UInt8>) { self.b = b }
    mutating func top() throws -> J { let v = try value(); ws(); if i != b.count { throw Bad() }; return v }
    mutating func ws() { while i < b.count, b[i] == 32 || b[i] == 10 || b[i] == 13 || b[i] == 9 { i += 1 } }
    mutating func eat(_ c: UInt8) throws { ws(); guard i < b.count, b[i] == c else { throw Bad() }; i += 1 }
    mutating func word(_ s: String, _ v: J) throws -> J { for c in s.utf8 { guard i < b.count, b[i] == c else { throw Bad() }; i += 1 }; return v }
    mutating func value() throws -> J { ws(); guard i < b.count else { throw Bad() }
      switch b[i] { case 123: i += 1; var o = Obj(); ws(); if i < b.count, b[i] == 125 { i += 1; return .obj(o) }; while true { ws(); let k = try str(); try eat(58); o[k] = try value(); ws(); guard i < b.count else { throw Bad() }; if b[i] == 44 { i += 1 } else { try eat(125); return .obj(o) } }
        case 91: i += 1; var a: [J] = []; ws(); if i < b.count, b[i] == 93 { i += 1; return .arr(a) }; while true { a.append(try value()); ws(); guard i < b.count else { throw Bad() }; if b[i] == 44 { i += 1 } else { try eat(93); return .arr(a) } }
        case 34: return .str(try str()); case 116: return try word("true", .bool(true)); case 102: return try word("false", .bool(false)); case 110: return try word("null", .null)
        default: let s = i; while i < b.count, (b[i] >= 48 && b[i] <= 57) || b[i] == 45 || b[i] == 43 || b[i] == 46 || b[i] | 32 == 101 { i += 1 }; guard let n = Double(String(decoding: b[s..<i], as: UTF8.self)) else { throw Bad() }; return .num(n) } }
    mutating func str() throws -> String { guard i < b.count, b[i] == 34 else { throw Bad() }; i += 1; let s = i; while i < b.count, b[i] != 34, b[i] != 92 { i += 1 }; guard i < b.count else { throw Bad() }; if b[i] == 34 { i += 1; return String(decoding: b[s..<(i - 1)], as: UTF8.self) }
      var o = Array(b[s..<i]); func hex() throws -> UInt32 { guard i + 4 < b.count, let v = UInt32(String(decoding: b[(i + 1)...(i + 4)], as: UTF8.self), radix: 16) else { throw Bad() }; return v }
      while true { guard i < b.count else { throw Bad() }; let c = b[i]; if c == 34 { i += 1; return String(decoding: o, as: UTF8.self) }; if c != 92 { o.append(c); i += 1; continue }; i += 1; guard i < b.count else { throw Bad() }
        switch b[i] { case 110: o.append(10); case 116: o.append(9); case 114: o.append(13); case 98: o.append(8); case 102: o.append(12); case 117: var u = try hex(); i += 4; if u >= 0xD800, u < 0xDC00, i + 6 < b.count, b[i + 1] == 92, b[i + 2] == 117 { i += 2; let l = try hex(); i += 4; u = 0x10000 + (u - 0xD800) << 10 + (l &- 0xDC00) & 0x3FF }; o += Array(String(UnicodeScalar(u) ?? "?").utf8); default: o.append(b[i]) }; i += 1 } } } }
extension Obj: ExpressibleByDictionaryLiteral { init(dictionaryLiteral l: (String, J)...) { self.init(); for (k, v) in l { self[k] = v } } }
