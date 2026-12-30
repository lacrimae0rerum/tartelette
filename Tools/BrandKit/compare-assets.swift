#!/usr/bin/env swift
//
// Tartelette BrandKit — asset comparison used by `make check-assets`.
//
// Every rendered file must match the committed one byte-exactly, except the two
// menu bar glyph PDFs. The macOS PDF writer varies the emitted object numbers,
// dictionary key order and cross-reference layout between system versions, so
// for those two glyphs the comparison is semantic and visual instead:
//
//   * Semantic: the decoded content and ICC streams must be byte-identical,
//     independent of object
//     numbering and key order. The pinned metadata strings (Producer, dates)
//     and the multiset of structure keys are compared order-independently.
//   * Visual: both documents are rasterized with CoreGraphics at 1x through 8x and the pixel buffers must be identical (no third-party tools).
//
// Before comparing anything, a self-test runs on synthetic PDFs produced by the
// same CoreGraphics APIs: an altered glyph must be rejected (negative control),
// internal serialization differences — an object-number swap when the classic
// xref layout allows it, otherwise an EOL-style flip — must be accepted while
// the bytes differ, and the byte-exact fallback must still catch any other
// file difference.
//
// Usage:
//   swift Tools/BrandKit/compare-assets.swift <renderedRoot> <committedRoot> <item>...
//
// Roots are Tartelette/ directories (the temp folder rendered by render.swift
// and the committed one); items are paths relative to the root, as listed in
// BRAND_ASSETS in the Makefile.

import AppKit
import CoreGraphics
import Foundation

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

enum CompareError: Error, CustomStringConvertible {
  case unreadable(String)

  var description: String {
    switch self {
    case .unreadable(let what): return "unreadable \(what)"
    }
  }
}

// MARK: - Regex helpers

func regexMatches(_ pattern: String, in text: String) -> [String] {
  guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
  let ns = text as NSString
  return re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    .map { ns.substring(with: $0.range) }
}

func regexCaptures(_ pattern: String, in text: String) -> [String] {
  guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
  let ns = text as NSString
  return re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    .compactMap { $0.numberOfRanges > 1 ? ns.substring(with: $0.range(at: 1)) : nil }
}

// MARK: - PDF extraction

/// BrandKit emits direct-length, Flate-compressed streams. Use byte offsets, including
/// when binary data contains CRLF. Compare decoded data exactly, including the ICC profile.
func pdfSemantics(of data: Data) throws -> (streams: [Data], keys: [String], metadata: [String]) {
  guard let text = String(data: data, encoding: .isoLatin1) else {
    throw CompareError.unreadable("PDF bytes")
  }
  let bodyless = NSMutableString(string: text)
  let header = try NSRegularExpression(pattern: #"(?s)<<(?:(?!>>).)*?/Length\s+(\d+)\b(?:(?!>>).)*?>>\s*stream\r?\n"#)
  let matches = header.matches(in: text, range: NSRange(location: 0, length: bodyless.length))
  var streams = [Data]()
  for match in matches.reversed() {
    let start = NSMaxRange(match.range)
    guard bodyless.substring(with: match.range).contains("/FlateDecode"),
          let length = Int(bodyless.substring(with: match.range(at: 1))),
          length > 2, start <= data.count, length <= data.count - start else {
      throw CompareError.unreadable("PDF stream header")
    }
    let body = data[(start + 2)..<(start + length)] // Drop the two-byte zlib wrapper.
    let decoded = try (body as NSData).decompressed(using: .zlib) as Data
    guard !decoded.isEmpty else { throw CompareError.unreadable("empty PDF stream") }
    streams.append(decoded)
    bodyless.deleteCharacters(in: NSRange(location: start, length: length))
  }
  guard !streams.isEmpty, streams.count == regexMatches(#"\bendstream\b"#, in: bodyless as String).count else {
    throw CompareError.unreadable("unexpected PDF streams")
  }
  let keys = regexMatches(#"/[^\x00\t\n\f\r /()<>\[\]{}%]+"#, in: bodyless as String).sorted()
  let metadata = regexCaptures(
    #"/(?:Producer|CreationDate|ModDate)\s*\(((?:\\.|[^\\)])*)\)"#, in: bodyless as String
  ).sorted()
  return (streams.sorted { $0.lexicographicallyPrecedes($1) }, keys, metadata)
}

/// Rasterizes page 1 at the given scale into an sRGB RGBA8 buffer.
func rasterize(_ url: URL, scale: Int) throws -> (pixels: [UInt8], width: Int, height: Int) {
  guard let doc = CGPDFDocument(url as CFURL), doc.numberOfPages == 1, let page = doc.page(at: 1) else {
    throw CompareError.unreadable("PDF document \(url.path)")
  }
  let box = page.getBoxRect(.mediaBox)
  guard box == CGRect(x: 0, y: 0, width: 18, height: 18), page.rotationAngle == 0 else { throw CompareError.unreadable("PDF media box") }
  let w = max(1, Int((box.width * CGFloat(scale)).rounded()))
  let h = max(1, Int((box.height * CGFloat(scale)).rounded()))
  var pixels = [UInt8](repeating: 0, count: w * h * 4)
  try pixels.withUnsafeMutableBytes { ptr in
    guard let ctx = CGContext(
      data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw CompareError.unreadable("bitmap context for \(url.path)") }
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    ctx.drawPDFPage(page)
  }
  return (pixels, w, h)
}

func pixelMismatch(_ a: [UInt8], _ b: [UInt8]) -> (pixels: Int, maxDelta: Int) {
  var count = 0
  var maxDelta = 0
  for i in stride(from: 0, to: min(a.count, b.count), by: 4) {
    var delta = 0
    for k in 0..<4 {
      delta = max(delta, abs(Int(a[i + k]) - Int(b[i + k])))
    }
    if delta > 0 {
      count += 1
      maxDelta = max(maxDelta, delta)
    }
  }
  return (count, maxDelta)
}

/// Compares a committed glyph PDF (reference) against the freshly rendered one
/// (candidate). Returns human-readable differences; empty means equivalent.
func compareGlyphPDFs(reference: URL, candidate: URL, rel: String) throws -> [String] {
  var diffs: [String] = []
  let ref = try pdfSemantics(of: Data(contentsOf: reference))
  let cand = try pdfSemantics(of: Data(contentsOf: candidate))

  if ref.streams != cand.streams {
    diffs.append("\(rel): content streams differ")
  }
  if ref.keys != cand.keys {
    diffs.append("\(rel): PDF structure keys differ")
  }
  if ref.metadata != cand.metadata {
    diffs.append("\(rel): PDF metadata strings differ")
  }

  for scale in 1...8 {
    let a = try rasterize(reference, scale: scale)
    let b = try rasterize(candidate, scale: scale)
    if a.pixels != b.pixels {
      let (pixels, delta) = pixelMismatch(a.pixels, b.pixels)
      diffs.append("\(rel): raster differs at \(scale)x (\(pixels) of \(a.width)x\(a.height) pixels, max channel delta \(delta))")
    }
  }
  return diffs
}

// MARK: - Tree walk

/// Files compared semantically instead of byte-exactly (macOS PDF writer drift).
let glyphPDFs: Set<String> = ["MenuBarIcon.pdf", "MenuBarIconActive.pdf"]

func compareFile(staged: URL, committed: URL, rel: String) throws -> [String] {
  if staged.pathExtension == "pdf", glyphPDFs.contains(staged.lastPathComponent) {
    return try compareGlyphPDFs(reference: committed, candidate: staged, rel: rel)
  }
  let a = try Data(contentsOf: staged)
  let b = try Data(contentsOf: committed)
  return a == b ? [] : ["\(rel): bytes differ (\(a.count) vs \(b.count) bytes)"]
}

func compareEntry(staged: URL, committed: URL, rel: String) throws -> [String] {
  let fm = FileManager.default
  let aIsDir = fm.fileExists(atPath: staged.path) && (try? staged.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
  let bIsDir = fm.fileExists(atPath: committed.path) && (try? committed.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
  guard fm.fileExists(atPath: staged.path) else { return ["\(rel): missing from the rendered assets"] }
  guard fm.fileExists(atPath: committed.path) else { return ["\(rel): missing from the committed assets"] }
  if aIsDir != bIsDir { return ["\(rel): file/directory type differs"] }
  if aIsDir {
    var diffs: [String] = []
    let namesA = try fm.contentsOfDirectory(atPath: staged.path).sorted()
    let namesB = try fm.contentsOfDirectory(atPath: committed.path).sorted()
    for name in namesA where !namesB.contains(name) {
      diffs.append("\(rel)/\(name): missing from the committed assets")
    }
    for name in namesB where !namesA.contains(name) {
      diffs.append("\(rel)/\(name): missing from the rendered assets")
    }
    for name in namesA where namesB.contains(name) {
      diffs += try compareEntry(
        staged: staged.appendingPathComponent(name),
        committed: committed.appendingPathComponent(name),
        rel: "\(rel)/\(name)"
      )
    }
    return diffs
  }
  return try compareFile(staged: staged, committed: committed, rel: rel)
}

func compareTrees(staged: URL, committed: URL, items: [String]) throws -> [String] {
  var diffs: [String] = []
  for item in items {
    diffs += try compareEntry(
      staged: staged.appendingPathComponent(item),
      committed: committed.appendingPathComponent(item),
      rel: item
    )
  }
  return diffs
}

// MARK: - Self-test

/// Draws a small glyph (stroked circle + filled rect) into a fresh CoreGraphics
/// PDF, optionally shifted — the negative control artwork.
func drawTestGlyph(to url: URL, shift: CGFloat) throws {
  var box = CGRect(x: 0, y: 0, width: 18, height: 18)
  guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else {
    throw CompareError.unreadable("PDF context for \(url.path)")
  }
  ctx.beginPDFPage(nil)
  let black = CGColor(gray: 0, alpha: 1)
  ctx.setStrokeColor(black)
  ctx.setFillColor(black)
  ctx.setLineWidth(1.5)
  ctx.setLineCap(.round)
  ctx.setLineJoin(.round)
  ctx.strokeEllipse(in: CGRect(x: 3 + shift, y: 3, width: 12, height: 12))
  ctx.fill(CGRect(x: 6, y: 6, width: 6, height: 5))
  ctx.endPDFPage()
  ctx.closePDF()
}

/// Rewrites the PDF with two whole objects renumbered: object headers,
/// indirect references and the two classic xref-table entries swap in place
/// (byte length preserved), producing a document that is semantically
/// identical but byte-different — the difference class macOS 27 introduces.
/// Returns nil when the layout does not allow the fixed-width surgery.
func swapObjectNumbers(_ data: Data) -> Data? {
  guard let text = String(data: data, encoding: .isoLatin1) else { return nil }
  let numbers = regexCaptures(#"(?m)^(\d+) 0 obj\b"#, in: text).compactMap { Int($0) }
  let unique = Array(Set(numbers)).sorted()
  guard unique.count >= 2, unique.allSatisfy({ $0 < 10 }) else { return nil }
  let n = unique[unique.count - 2], m = unique[unique.count - 1]

  func swapAll(_ text: String, _ x: String, _ y: String) -> String {
    // Sentinel matches the replaced length so offsets never shift; a long run of
    // control bytes cannot appear in a real PDF by chance.
    let sentinel = String(repeating: "\u{1}", count: x.count)
    var t = text.replacingOccurrences(of: x, with: sentinel)
    t = t.replacingOccurrences(of: y, with: x)
    return t.replacingOccurrences(of: sentinel, with: y)
  }

  var t = swapAll(text, "\(n) 0 obj", "\(m) 0 obj")
  t = swapAll(t, "\(n) 0 R", "\(m) 0 R")

  // Classic xref table only (no cross-reference streams): it sits between the
  // last "xref" keyword that is not part of "startxref" and the final "trailer".
  guard let trailer = t.range(of: "trailer", options: .backwards),
        let xref = t.range(of: "xref", options: .backwards, range: t.startIndex..<trailer.lowerBound)
  else { return nil }
  let tableNS = String(t[xref.upperBound..<trailer.lowerBound]) as NSString
  let entryRe = try! NSRegularExpression(pattern: #"\d{10} \d{5} [nf]"#)
  let entries = entryRe.matches(in: tableNS as String, range: NSRange(location: 0, length: tableNS.length))
  guard entries.count > max(n, m) else { return nil }
  // Single subsection "0 <count>" starting at object 0: entry i is object i
  // (object 0 is the free head), otherwise the mapping is unknowable here.
  let head = (tableNS as String).drop(while: { $0 == "\r" || $0 == "\n" })
  guard head.hasPrefix("0 \(entries.count)") else { return nil }
  let a = entries[n].range, b = entries[m].range
  guard a.length == b.length else { return nil }
  var table = tableNS as String
  table = (table as NSString).replacingCharacters(in: a, with: tableNS.substring(with: b))
  table = (table as NSString).replacingCharacters(in: b, with: tableNS.substring(with: a))
  t = String(t[..<xref.upperBound]) + table + String(t[trailer.lowerBound...])
  guard let out = t.data(using: .isoLatin1) else { return nil }
  return out == data ? nil : out
}

/// Flips the line terminator after the first object header between \n and \r
/// (same byte length; both are legal PDF EOLs) — a format-agnostic internal
/// serialization difference the comparator must tolerate. Returns nil when no
/// such terminator exists.
func flipFirstEOL(_ original: Data) -> Data? {
  guard let text = String(data: original, encoding: .isoLatin1) else { return nil }
  guard let header = regexMatches(#"(?m)^\d+ 0 obj\b"#, in: text).first,
        let range = text.range(of: header) else { return nil }
  let after = range.upperBound
  guard after < text.endIndex else { return nil }
  let flipped: Character
  switch text[after] {
  case "\r": flipped = "\n"
  case "\n": flipped = "\r"
  default: return nil
  }
  var out = text
  out.replaceSubrange(after..<text.index(after: after), with: String(flipped))
  guard let data = out.data(using: .isoLatin1), data != original else { return nil }
  return data
}

/// Proves on synthetic CoreGraphics PDFs that the comparator (1) rejects an
/// altered glyph, (2) accepts internal serialization differences (object
/// renumbering when the classic xref layout allows it, an EOL-style flip
/// otherwise) while the bytes differ, and (3) keeps byte-exact comparison for
/// everything else.
func runSelfTest() throws {
  let fm = FileManager.default
  let dir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("brandkit-selftest-\(UUID().uuidString)", isDirectory: true)
  try fm.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: dir) }

  let aURL = dir.appendingPathComponent("glyph-a.pdf")
  let bURL = dir.appendingPathComponent("glyph-b.pdf")
  let swapURL = dir.appendingPathComponent("glyph-a-swap.pdf")
  try drawTestGlyph(to: aURL, shift: 0)
  try drawTestGlyph(to: bURL, shift: 0.25)

  // (1) Negative control: an altered glyph must be rejected, semantically and
  // visually. A 0.25 pt shift can be invisible at 1x but must show at 8x.
  let altered = try compareGlyphPDFs(reference: aURL, candidate: bURL, rel: "self-test/altered")
  guard altered.contains(where: { $0.contains("content streams differ") }),
        altered.contains(where: { $0.contains("raster differs") }) else {
    throw CompareError.unreadable("self-test: altered glyph was NOT detected: \(altered)")
  }

  // (2) Positive control: internal serialization drift must be accepted. The
  // object-number swap is the exact macOS 27 difference class; when the file
  // layout does not allow that surgery, the EOL flip keeps the control active
  // on any writer. At least one twin must exist and the bytes must differ.
  let aData = try Data(contentsOf: aURL)
  var twins: [(String, Data)] = []
  if let swapped = swapObjectNumbers(aData) { twins.append(("object-number swap", swapped)) }
  if let eol = flipFirstEOL(aData) { twins.append(("EOL-style flip", eol)) }
  guard !twins.isEmpty else {
    throw CompareError.unreadable("self-test: no serialization twin could be built")
  }
  for (kind, twin) in twins {
    try twin.write(to: swapURL)
    guard twin != aData else {
      throw CompareError.unreadable("self-test: \(kind) twin is byte-identical (control is void)")
    }
    let tolerated = try compareGlyphPDFs(reference: aURL, candidate: swapURL, rel: "self-test/swapped")
    guard tolerated.isEmpty else {
      throw CompareError.unreadable("self-test: \(kind) was rejected: \(tolerated)")
    }
  }

  // (3) Byte-exact fallback through the real dispatch: a byte-different glyph
  // twin is tolerated under the glyph name, while any other file difference is
  // still reported byte-exactly.
  let treeA = dir.appendingPathComponent("a/MenuBarIcon.imageset", isDirectory: true)
  let treeB = dir.appendingPathComponent("b/MenuBarIcon.imageset", isDirectory: true)
  try fm.createDirectory(at: treeA, withIntermediateDirectories: true)
  try fm.createDirectory(at: treeB, withIntermediateDirectories: true)
  let json = #"{"images":[{"filename":"MenuBarIcon.pdf","idiom":"universal"}]}"#
  try json.data(using: .utf8)!.write(to: treeA.appendingPathComponent("Contents.json"))
  try json.data(using: .utf8)!.write(to: treeB.appendingPathComponent("Contents.json"))
  try fm.copyItem(at: aURL, to: treeA.appendingPathComponent("MenuBarIcon.pdf"))
  try fm.copyItem(at: swapURL, to: treeB.appendingPathComponent("MenuBarIcon.pdf"))
  let identical = try compareTrees(staged: dir.appendingPathComponent("a"), committed: dir.appendingPathComponent("b"), items: ["MenuBarIcon.imageset"])
  guard identical.isEmpty else {
    throw CompareError.unreadable("self-test: equivalent trees flagged: \(identical)")
  }
  try #"{"images":[]}"#.data(using: .utf8)!.write(to: treeB.appendingPathComponent("Contents.json"))
  let modified = try compareTrees(staged: dir.appendingPathComponent("a"), committed: dir.appendingPathComponent("b"), items: ["MenuBarIcon.imageset"])
  guard modified.count == 1, modified[0].contains("Contents.json") else {
    throw CompareError.unreadable("self-test: modified Contents.json not caught: \(modified)")
  }
  try fm.removeItem(at: treeA.appendingPathComponent("MenuBarIcon.pdf"))
  let missing = try compareTrees(staged: dir.appendingPathComponent("a"), committed: dir.appendingPathComponent("b"), items: ["MenuBarIcon.imageset"])
  guard missing.contains(where: { $0.contains("MenuBarIcon.pdf: missing from the rendered assets") }) else {
    throw CompareError.unreadable("self-test: missing rendered file not caught: \(missing)")
  }

  print("compare-assets: self-test OK — altered glyph rejected (\(altered.count) diffs), \(twins.map(\.0).joined(separator: " + ")) tolerated, byte-exact fallback enforced")
}

// MARK: - Entry point

let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
  FileHandle.standardError.write(
    "usage: swift Tools/BrandKit/compare-assets.swift <renderedRoot> <committedRoot> <item>...\n"
      .data(using: .utf8)!
  )
  exit(64)
}

do {
  try runSelfTest()
  let stagedRoot = URL(fileURLWithPath: arguments[1], isDirectory: true)
  let committedRoot = URL(fileURLWithPath: arguments[2], isDirectory: true)
  let items = Array(arguments[3...])
  let diffs = try compareTrees(staged: stagedRoot, committed: committedRoot, items: items)
  if !diffs.isEmpty {
    for diff in diffs { print("brand assets: \(diff)") }
    exit(1)
  }
  print("compare-assets: \(items.count) brand items match (glyph PDFs verified semantically and rasterized at 1x through 8x)")
} catch {
  FileHandle.standardError.write("compare-assets: \(error)\n".data(using: .utf8)!)
  exit(1)
}
