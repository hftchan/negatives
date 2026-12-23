import Foundation
/// Split a shell command into words, "> file" and "2> file". Enough for plug-in helper calls; no pipes.
func parseCommand(_ s: String) -> (args: [String], out: String?, err: String?) { let c = Array(s.utf8); var w: [String] = [], out: String?, err: String?, i = 0, to = 0; func sp(_ b: UInt8) -> Bool { b == 32 || (b >= 9 && b <= 13) }
  while i < c.count { if sp(c[i]) { i += 1; continue }; if c[i] == 62 || (c[i] == 50 && i + 1 < c.count && c[i + 1] == 62) { to = c[i] == 62 ? 1 : 2; i += to; continue }
    var t: [UInt8] = []; while i < c.count, !sp(c[i]), c[i] != 62 { switch c[i] { case 39: i += 1; while i < c.count, c[i] != 39 { t.append(c[i]); i += 1 }; i += 1
        case 34: i += 1; while i < c.count, c[i] != 34 { if c[i] == 92, i + 1 < c.count, [34, 92, 36, 96].contains(c[i + 1]) { i += 1 }; t.append(c[i]); i += 1 }; i += 1
        case 92: if i + 1 < c.count { t.append(c[i + 1]) }; i += 2
        default: t.append(c[i]); i += 1 } }
    let v = String(decoding: t, as: UTF8.self); if to == 1 { out = v } else if to == 2 { err = v } else { w.append(v) }; to = 0 }; return (w, out, err) }
/// Lightroom's plug-in asks for several independent readings of one picture in a single command:
/// <load, prepare, -write mpr:X +delete> ( mpr:X ... -write info: +delete ) ( mpr:X ... ) <rest>. The same work as separate commands, or nil when the shape is different.
func split(_ a: [String]) -> [[String]]? { guard let w = a.indices.first(where: { a[$0] == "-write" && $0 + 2 < a.count && a[$0 + 1].hasPrefix("mpr:") && a[$0 + 2] == "+delete" }) else { return nil }; let x = a[w + 1], head = Array(a[0..<(w + 3)]); if head.contains("(") { return nil }; var parts: [[String]] = [], i = w + 3
  while i + 1 < a.count, a[i] == "(", a[i + 1] == x { var d = 0, j = i; repeat { if a[j] == "(" { d += 1 } else if a[j] == ")" { d -= 1 }; j += 1 } while d > 0 && j < a.count; let g = Array(a[i..<j]); if d > 0 || Array(g.suffix(4)) != ["-write", "info:", "+delete", ")"] || g.filter({ $0.hasPrefix("mpr:") }).count != 1 || g.filter({ $0 == "-write" }).count != 1 { break }; parts.append(head + g + ["null:"]); i = j }
  let rest = Array(a[i...]); if parts.count < 2 || rest.isEmpty || rest.contains(where: { $0.hasPrefix("mpr:") && $0 != x }) { return nil }; return parts + [head + rest] }
final class Magick { let lanes: Workers, tmp: String; private let n = Locked(0)
  init(_ lanes: Int, tmp: String) { self.lanes = Workers("magick", lanes); self.tmp = tmp; nr_magick_start() }
  /// done is called on some helper thread. Printed text comes back as one string, in the order of the command
  func run(_ args: [String], _ done: @escaping (Int, String, String) -> Void) { let parts = split(args) ?? [args], left = Locked((n: parts.count, code: 0, out: [String](repeating: "", count: parts.count), err: [String]()))
    for (k, p) in parts.enumerated() { lanes.add { [self] in let id = n.use { v -> Int in v += 1; return v }; var texts: [String] = [], keys = Set<String>()
        let a = p.enumerated().map { i, t -> String in if t.hasPrefix("mpr:") { keys.insert("\(t.dropFirst(4))_\(id)"); return "\(t)_\(id)" }; if ["info:", "info:-", "txt:", "txt:-"].contains(t) { let f = "\(tmp)/i\(id).\(i)"; texts.append(f); return t.prefix(4) + ":" + f }; if t.hasPrefix("/") { var b = [CChar](repeating: 0, count: 2200); if nr_real(t, &b) != 0 { return String(cString: b) } }; return t }
        var v: [UnsafeMutablePointer<CChar>?] = (["magick"] + a).map { strdup($0) }, e: UnsafeMutablePointer<CChar>?; let code = Int(nr_magick(Int32(v.count), &v, &e)); v.forEach { free($0) }; keys.forEach { nr_magick_forget($0) }
        let text = texts.map { f -> String in defer { unlink(f) }; return (try? String(contentsOfFile: f, encoding: .utf8)) ?? "" }.joined(), err = e.map { String(cString: $0) } ?? ""; free(e)
        if let r = left.use({ s -> (Int, String, String)? in s.n -= 1; s.out[k] = text; if code != 0 { s.code = code }; if !err.isEmpty { s.err.append(err) }; return s.n == 0 ? (s.code, s.out.joined(), s.err.joined(separator: "\n")) : nil }) { done(r.0, r.1, r.2) } } } } }
