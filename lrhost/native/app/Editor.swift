import SwiftUI

struct EditorView: View {
  let roll: Roll
  @Environment(Model.self) private var m
  @State private var port = Viewport.shared
  @State private var referencePort = Viewport()
  @State private var reference: Photo?
  @State private var referenceLabel = ""
  @State private var syncZoom = true
  @State private var tool = Tool.none
  @State private var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
  @State private var ratio = Ratio.free
  @State private var all = false
  @State private var allWB = true
  @State private var height = 0.5
  @State private var from: Double?
  @State private var bare = false
  @State private var naming = false
  @State private var name = ""
  @State private var working = false
  @State private var pendingDelete: EditVersion?
  @AppStorage("editor.strip") private var showStrip = true
  @AppStorage("editor.width") private var width = 364.0
  @AppStorage("editor.grid") private var grid = CropGrid.thirds
  @AppStorage("editor.largeThumbs") private var largeThumbs = true
  @State private var collapsed = false
  enum Tool { case none, crop, border }
  private var list: [Photo] { !m.editingFilm ? roll.photos : m.convertSet }

  var body: some View {
    GeometryReader { g in
      if let p = m.current {
        workspace(p, g.size)
      }
    }
    .background(.black)
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(m.editingFilm || tool != .none || working)
    .toolbarBackground(.black, for: .navigationBar)
    .toolbar { if let p = m.current { toolbar(p) } }
    .onReceive(NotificationCenter.default.publisher(for: .tool)) { notice in
      guard let p = m.current else { return }
      switch notice.object as? String {
      case "crop": beginCrop(p); crop = CGRect(x: 0.08, y: 0.1, width: 0.8, height: 0.78)
      case "border": port.reset(); tool = .border
      case "compare": pin(p)
      case "single": reference = nil
      case "Film", "Tone", "Color": break
      default: leave()
      }
    }
    .onAppear { port.reset() }
    .onChange(of: m.current) { if tool != .none { leave() }; bare = false; if let p = m.current { port.clamp(p) } }
    .onChange(of: m.panel?.id) { collapsed = false }
    .onChange(of: m.filmLabSession != nil) { _, open in if open { collapsed = false } }
    .onChange(of: m.current) { UISelectionFeedbackGenerator().selectionChanged() }
    .alert("Save Version", isPresented: $naming) {
      TextField("Version name", text: $name)
      Button("Cancel", role: .cancel) {}
      Button("Save") {
        guard let p = m.current else { return }
        let title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        perform { try await m.saveVersion(p, name: title) }
      }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    .confirmationDialog("Delete this version?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { version in
      Button("Delete “\(version.name)”", role: .destructive) {
        guard let p = m.current else { return }
        p.versions.removeAll { $0.id == version.id }
        m.keep(p)
      }
    }
  }

  @ViewBuilder private func workspace(_ p: Photo, _ size: CGSize) -> some View {
    let metrics = EditorLayout(size: size, preferred: width)
    let roomy = metrics.roomy, side = metrics.side
    let showTools = !collapsed || tool != .none
    let sideWidth = metrics.inspector
    let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
    layout {
      VStack(spacing: 0) {
        photos(p)
        if tool == .none && (showStrip || roomy) { strip(p, roomy: roomy) }
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      if showTools {
        if side { Divider().opacity(0.4) }
        inspector(p, side: side, roomy: roomy, size: size)
          .frame(width: side ? sideWidth : nil)
          .background(side ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color(white: 0.09)))
      }
    }
    .disabled(working)
    .overlay { if working { ProgressView().padding().glass() } }
  }

  @ViewBuilder private func photos(_ p: Photo) -> some View {
    GeometryReader { g in
      let horizontal = g.size.width >= g.size.height
      let layout = horizontal ? AnyLayout(HStackLayout(spacing: 1)) : AnyLayout(VStackLayout(spacing: 1))
      layout {
        if let ref = reference, tool == .none {
          Preview(photo: ref, view: syncZoom ? port : referencePort)
            .id("\(ObjectIdentifier(ref)) \(syncZoom)") // a picture keeps the part it was made with
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .topLeading) { badge("A  ·  " + referenceLabel) }
            .overlay(alignment: .topTrailing) {
              HStack(spacing: 6) {
                Button { syncZoom.toggle() } label: {
                  Label(syncZoom ? "Linked" : "Free", systemImage: syncZoom ? "link" : "link.badge.plus")
                    .font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 6).glass()
                }.hoverEffect(.highlight)
                Button { reference = nil } label: { Image(systemName: "xmark.circle.fill").font(.title2).padding(6) }
                  .foregroundStyle(.white).accessibilityLabel("End comparison").hoverEffect(.highlight)
              }.padding(6)
            }
        }
        picture(p)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .overlay(alignment: .topLeading) {
            if reference != nil && tool == .none { badge("B  ·  " + p.title) }
          }
      }
    }
  }

  private func badge(_ text: String) -> some View {
    Text(text).font(.caption.weight(.semibold)).lineLimit(1).padding(.horizontal, 12).padding(.vertical, 6)
      .glass().padding(10).padding(.trailing, 42).allowsHitTesting(false)
  }

  @ViewBuilder private func inspector(_ p: Photo, side: Bool, roomy: Bool, size: CGSize) -> some View {
    if m.filmLabSession != nil {
      VStack(spacing: 0) {
        if !side { grabber(size.height) }
        FilmLabPanel(photo: p)
      }.frame(height: side ? nil : size.height * height)
    } else if let w = m.panel {
      VStack(spacing: 0) {
        if !side { grabber(size.height) }
        if !w.sliders.isEmpty { SliderPresets(w: w).font(.subheadline).padding(.vertical, 6) }
        Panel(w: w)
      }.frame(height: side ? nil : size.height * height)
    } else if side {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if tool == .none {
            Text(p.title).font(.title3.weight(.semibold)).lineLimit(1)
            if let shot = p.shot {
              Text("\(shot.info.make) \(shot.info.model)\n\(p.pixels.0) × \(p.pixels.1) px")
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            toolRow(p, side: true)
            Divider()
            Button { pin(p) } label: { Label(reference == nil ? "Pin for Comparison" : "Replace Reference", systemImage: "rectangle.split.2x1") }
            if reference != nil { Button("End Comparison") { reference = nil } }
            Divider()
            HStack {
              Text("Versions").font(.headline)
              Spacer()
              Button { beginVersion(p) } label: { Image(systemName: "plus.circle") }.accessibilityLabel("Save version")
            }
            if p.versions.isEmpty {
              Text("Save a version to compare or restore these edits later.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(p.versions.reversed()) { v in
              HStack {
                Button { pin(p, v) } label: { Label(v.name, systemImage: "rectangle.split.2x1").lineLimit(1) }
                Spacer()
                Menu { versionActions(v, p) } label: { Image(systemName: "ellipsis.circle").padding(5) }
              }
            }
            if roomy {
              Divider()
              HStack(spacing: 8) {
                Button { m.copyCurrentFilmLook(p) } label: { Label("Copy Look", systemImage: "doc.on.doc").frame(maxWidth: .infinity) }
                  .buttonStyle(.bordered).controlSize(.small).keyboardShortcut("c", modifiers: [.command, .shift]).hoverEffect(.highlight)
                Button { m.pasteFilmLook(to: p) } label: { Label("Paste", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity) }
                  .buttonStyle(.bordered).controlSize(.small).disabled(m.copiedFilmLook == nil).keyboardShortcut("v", modifiers: [.command, .shift]).hoverEffect(.highlight)
              }
              Toggle("Filmstrip", isOn: $showStrip)
              Slider(value: $width, in: 320...480, step: 4) { Text("Inspector width") }
              Text("Inspector width · \(Int(width)) pt").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
          } else { tools(p) }
        }.padding(16)
      }.frame(maxHeight: .infinity).disabled(p.shot == nil || m.phase != .ready || m.plugBusy)
    } else if tool == .none {
      toolRow(p, side: false).padding(.horizontal, 14).padding(.vertical, 10)
    } else {
      ViewThatFits(in: .vertical) {
        tools(p).fixedSize(horizontal: false, vertical: true)
        ScrollView { tools(p) }.frame(height: size.height * 0.43)
      }.frame(maxHeight: size.height * 0.45)
    }
  }

  @ToolbarContentBuilder private func toolbar(_ p: Photo) -> some ToolbarContent {
    ToolbarItem(placement: .principal) {
      VStack(spacing: 0) {
        HStack(spacing: 5) {
          if m.liveSyncConnected { Circle().fill(.green).frame(width: 6, height: 6) }
          Text(p.title).font(.subheadline.weight(.semibold)).lineLimit(1)
        }
        Text(place(p)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
      }
    }
    if tool == .none {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Menu {
          Button(reference == nil ? "Pin for Comparison" : "Replace Reference", systemImage: "rectangle.split.2x1") { pin(p) }
          if reference != nil { Button("End Comparison") { reference = nil } }
          if !m.editingFilm {
            Button("Save Version…", systemImage: "plus.square.on.square") { beginVersion(p) }
            ForEach(p.versions.reversed()) { v in Menu(v.name) { versionActions(v, p) } }
            Divider()
            Menu("Engine: \(m.engineMode == .builtin ? "Film Lab" : "NLP")") {
              ForEach(ConversionEngine.allCases) { eng in
                Button {
                  m.engineMode = eng
                  m.say("Engine: \(eng.rawValue)")
                } label: {
                  if m.engineMode == eng { Label(eng.rawValue, systemImage: "checkmark") }
                  else { Text(eng.rawValue) }
                }
                .disabled(eng == .plugin && !m.pluginReady)
              }
            }
          }
          Divider()
          Toggle("Filmstrip", isOn: $showStrip).keyboardShortcut("s", modifiers: [])
          Button(collapsed ? "Show Controls" : "Hide Controls", systemImage: "sidebar.right") { collapsed.toggle() }.keyboardShortcut("\\", modifiers: [])
          Button(bare ? "Show Positive" : "Show Negative", systemImage: "eye") { bare.toggle() }.keyboardShortcut(.space, modifiers: [])
        } label: { Label("Compare and versions", systemImage: "rectangle.split.2x1") }
        .disabled(p.shot == nil || working)
        if !m.editingFilm {
          Button("Export", systemImage: "square.and.arrow.up") { m.choosing = [p] }.keyboardShortcut("e", modifiers: .command).disabled(p.eid == nil || working)
        }
      }
    }
  }

  private func perform(_ action: @escaping @MainActor () async throws -> Void) {
    working = true
    Task { @MainActor in
      defer { working = false }
      do { try await action() } catch { m.say(error.localizedDescription) }
    }
  }

  private func beginVersion(_ p: Photo) {
    name = "Version \(p.versions.count + 1)"
    naming = true
  }
  @ViewBuilder private func versionActions(_ v: EditVersion, _ p: Photo) -> some View {
    Button("Compare", systemImage: "rectangle.split.2x1") { pin(p, v) }
    Button("Restore", systemImage: "arrow.uturn.backward") {
      perform {
        try await m.saveVersion(p, name: "Before restoring " + v.name)
        try await m.restoreVersion(v, to: p)
        port.reset()
      }
    }
    Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = v }
  }
  private func pin(_ p: Photo, _ v: EditVersion? = nil) {
    let ref = Photo(p.roll, p.name)
    ref.shot = p.shot
    ref.reference = true
    ref.s = p.s
    if let v {
      guard let saved = try? J(parse: v.settings), let settings = saved.object else { m.say("Cannot read this version"); return }
      ref.s = settings
    }
    ref.rot = v?.rotation ?? p.rot
    ref.framing = v?.framing ?? p.framing
    referenceLabel = v?.name ?? p.title
    referencePort.reset()
    port.reset()
    reference = ref
  }
  private func place(_ p: Photo) -> String { "\((list.firstIndex(of: p) ?? 0) + 1) of \(list.count)" + (p.shot.map { $0.info.iso > 0 ? " · ISO \(Int($0.info.iso))" : "" } ?? "") }
  private func picture(_ p: Photo) -> some View { ZStack { if port.sharp == 0, let t = p.thumb { Image(uiImage: t).resizable().aspectRatio(contentMode: .fit).opacity(p.shot == nil ? 1 : 0) }; Preview(photo: p, view: port, bare: bare, tapped: tool == .border ? { m.pickBorder(p, $0.x, $0.y, all: allWB); tool = .none } : m.greyPick ? { m.greyPick = false; m.pickGrey(p, $0.x, $0.y) } : m.dustTool != nil ? { m.tapDust(p, $0, perPoint: port.perPoint(p)) } : nil, swiped: { step($0) }, hold: { bare = $0 }, dusting: m.dustTool != nil, hairFrom: m.hairFrom); if tool == .crop {
          if port.draft == nil { CropFrame(photo: p, port: port, rect: $crop, ratio: ratio, grid: grid) }
          else { GridOverlay(rect: port.place(p).at, grid: grid).allowsHitTesting(false) }
        }
      if m.lightAt != nil && tool == .none && !bare && m.filmLabSession != nil { LightHandles(photo: p, port: port) }
      if let f = p.failed { ContentUnavailableView("Could Not Read This Photo", systemImage: "exclamationmark.triangle", description: Text(f)) } else if p.shot == nil { ProgressView() } }.clipped()
      .overlay(alignment: .bottom) { if m.plugBusy || !m.progress.isEmpty { HStack(spacing: 10) { ProgressView().controlSize(.small); Text(m.progress.isEmpty ? "Working…" : m.progress).font(.subheadline).lineLimit(1) }.padding(.horizontal, 16).padding(.vertical, 10).glass().padding(.bottom, 10) } else if bare { Text("Negative").font(.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6).glass().padding(.bottom, 10) } } }
  private func step(_ d: Int) { guard tool == .none, let p = m.current, let i = list.firstIndex(of: p), list.indices.contains(i + d) else { return }; go(list[i + d]) }
  private func go(_ p: Photo) { m.current = p; if !m.windows.isEmpty { m.activate(p) } }
  @ViewBuilder private func strip(_ p: Photo, roomy: Bool) -> some View {
    let side: CGFloat = roomy && largeThumbs ? 76 : 46
    let index = list.firstIndex(of: p) ?? 0
    if list.count > 1 {
      HStack(spacing: 4) {
        if roomy {
          Button("Previous", systemImage: "chevron.left") { step(-1) }.labelStyle(.iconOnly)
            .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0).frame(width: 40)
        }
        if showStrip {
          ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
              LazyHStack(spacing: 6) {
                ForEach(list) { q in
                  Button { go(q) } label: {
                    Thumb(photo: q).frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                      .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(q == p ? Color.film : .clear, lineWidth: 2) }
                      .overlay(alignment: .bottomTrailing) { if q.mark.touched { Circle().fill(q.done ? .film : .white).frame(width: 6, height: 6).shadow(radius: 1).padding(5) } }
                  }.buttonStyle(.plain).hoverEffect(.highlight).id(q.id).accessibilityLabel(q.title + MarkBadge.words(q.mark))
                    .contextMenu { Button("Pin for Comparison", systemImage: "pin") { pin(q) }.disabled(q.shot == nil) }
                }
              }.padding(.horizontal, 10)
            }.frame(height: side + 12)
              .onAppear { reader.scrollTo(p.id, anchor: .center) }
              .onChange(of: p) { withAnimation { reader.scrollTo(p.id, anchor: .center) } }
          }
        } else { Text(place(p)).font(.caption).monospacedDigit() }
        if roomy {
          Button("Next", systemImage: "chevron.right") { step(1) }.labelStyle(.iconOnly)
            .keyboardShortcut(.rightArrow, modifiers: []).disabled(index >= list.count - 1).frame(width: 40).hoverEffect(.highlight)
        }
      }.frame(minHeight: 42).padding(.horizontal, roomy ? 8 : 0).padding(.vertical, roomy ? 4 : 0)
        .background { if roomy { Color.clear.glass(RoundedRectangle(cornerRadius: 16, style: .continuous)) } }
        .padding(.horizontal, roomy ? 10 : 0).padding(.bottom, roomy ? 6 : 0)
    }
  }

  @ViewBuilder private func toolRow(_ p: Photo, side: Bool) -> some View {
    if side {
      VStack(spacing: 12) {
        HStack(spacing: 4) {
          ToolButton("Crop", "crop") { beginCrop(p) }.keyboardShortcut("c", modifiers: [])
          Spacer()
          ToolButton("Border", "eyedropper.halffull") { port.reset(); tool = .border }.keyboardShortcut("b", modifiers: [])
          Spacer()
          ToolButton("Rotate", "rotate.right") { m.rotate([p]) }.keyboardShortcut("r", modifiers: [])
        }
        convertButton(p, wide: true)
      }.disabled(p.shot == nil || m.phase != .ready || m.plugBusy)
    } else {
      HStack(spacing: 6) {
        ToolButton("Crop", "crop") { beginCrop(p) }
        ToolButton("Border", "eyedropper.halffull") { port.reset(); tool = .border }
        ToolButton("Rotate", "rotate.right") { m.rotate([p]) }
        Spacer(minLength: 4)
        convertButton(p, wide: false)
      }.disabled(p.shot == nil || m.phase != .ready || m.plugBusy)
    }
  }
  private func beginCrop(_ p: Photo) {
    crop = p.crop
    ratio = .free
    all = false
    port.reset()
    port.cropping = true
    port.adjustment = p.framing
    tool = .crop
  }
  private func leave() { tool = .none; port.reset() }
  @ViewBuilder private func tools(_ p: Photo) -> some View {
    if tool == .border {
      VStack(spacing: 12) {
        Text("Tap the unexposed film border").font(.headline)
        if roll.photos.count > 1 { Toggle("Use for the whole roll", isOn: $allWB) }
        Button("Cancel") { leave() }.buttonStyle(.bordered)
      }.padding()
    } else if tool == .crop {
      CropControls(photo: p, port: port, crop: $crop, ratio: $ratio, all: $all, grid: $grid, close: leave)
    }
  }
  private func grabber(_ H: Double) -> some View { Capsule().fill(.white.opacity(0.28)).frame(width: 38, height: 5).frame(maxWidth: .infinity).frame(height: 22).contentShape(Rectangle()).gesture(DragGesture(coordinateSpace: .global).onChanged { v in let s = from ?? height; from = s; height = min(0.8, max(0.25, s - v.translation.height / H)) }.onEnded { _ in from = nil }) }
  @ViewBuilder private func convertButton(_ p: Photo, wide: Bool) -> some View {
    let labelTitle = p.done ? "Edit" : (m.engineMode == .builtin ? "Film Lab" : "Convert")
    let l = Label(labelTitle, systemImage: p.done ? "slider.horizontal.3" : "wand.and.stars")
      .font(.headline).padding(.horizontal, 6).padding(.vertical, 3)
      .frame(maxWidth: wide ? .infinity : nil)
    let ready = roll.photos.filter { $0.shot != nil }
    if ready.count > 1 {
      Menu {
        Button("This Photo (\(m.engineMode == .builtin ? "Film Lab" : "NLP"))", systemImage: "photo") { m.convert([p], active: p) }
        Button("All \(ready.count) Photos", systemImage: "film.stack") { m.convert(ready, active: p) }
        if m.pluginReady {
          Divider()
          let other: ConversionEngine = m.engineMode == .builtin ? .plugin : .builtin
          Button("Switch to \(other.rawValue)", systemImage: "arrow.triangle.2.circlepath") {
            m.engineMode = other
            m.say("Engine: \(other.rawValue)")
          }
        }
      } label: { l }.menuStyle(.button).buttonStyle(.borderedProminent).foregroundStyle(.black).accessibilityIdentifier("convert")
    } else {
      Button { m.convert([p], active: p) } label: { l }.buttonStyle(.borderedProminent).foregroundStyle(.black).accessibilityIdentifier("convert")
    }
  } }
struct ToolButton: View { let t: String, i: String, f: () -> Void; init(_ t: String, _ i: String, _ f: @escaping () -> Void) { self.t = t; self.i = i; self.f = f }; @Environment(\.isEnabled) private var on
  var body: some View { Button(action: f) { VStack(spacing: 4) { Image(systemName: i).font(.system(size: 20)).frame(height: 24); Text(t).font(.caption2) }.frame(minWidth: 52).contentShape(Rectangle()) }.buttonStyle(.plain).hoverEffect(.highlight).opacity(on ? 1 : 0.35).accessibilityLabel(t) } }
enum Ratio: String, CaseIterable, Identifiable { case free = "Free", film = "3:2", square = "1:1", six7 = "7:6", six45 = "4:3", four5 = "5:4", wide = "16:9", panorama = "2:1", cinema = "65:24", paper = "7:5"; var id: String { rawValue }
  var value: Double? { self == .free ? nil : { let p = rawValue.split(separator: ":").map { Double($0)! }; return p[0] / p[1] }() }
  /// largest frame of this shape inside r; upright photos get the upright shape
  func fit(_ r: CGRect, _ p: Photo, portrait: Bool) -> CGRect { guard var v = value, let h = p.shot else { return r }; let W = r.width * Double(h.w), H = r.height * Double(h.h); if portrait != (p.rot & 1 == 1) { v = 1 / v }; let w = min(W, H * v), k = w / v; return CGRect(x: r.midX - w / Double(h.w) / 2, y: r.midY - k / Double(h.h) / 2, width: w / Double(h.w), height: k / Double(h.h)) } }
struct CropFrame: View { let photo: Photo, port: Viewport; @Binding var rect: CGRect; let ratio: Ratio; let grid: CropGrid; @State private var start: (CGRect, Int)?
  var body: some View { let at = port.place(photo).at, q = Viewport.turn(rect, photo.rot, Viewport.toScreen), f = CGRect(x: at.minX + q.minX * at.width, y: at.minY + q.minY * at.height, width: q.width * at.width, height: q.height * at.height)
    ZStack { Path { p in p.addRect(CGRect(origin: .zero, size: port.size)); p.addRect(f) }.fill(.black.opacity(0.55), style: FillStyle(eoFill: true)); GridOverlay(rect: f, grid: grid); Rectangle().stroke(.white, lineWidth: 1).frame(width: f.width, height: f.height).position(x: f.midX, y: f.midY); corners(f).stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .square)) }
      .contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 1).onChanged { v in guard at.width > 0, at.height > 0 else { return }; if start == nil { start = (q, grip(v.startLocation, f)) }; let (s, g) = start!; drag(s, g, v.translation.width / at.width, v.translation.height / at.height) }.onEnded { _ in start = nil }).accessibilityLabel("Crop frame") }
  private func corners(_ f: CGRect) -> Path { Path { p in let l = min(20, f.width / 3, f.height / 3); for (x, sx) in [(f.minX, 1.0), (f.maxX, -1.0)] { for (y, sy) in [(f.minY, 1.0), (f.maxY, -1.0)] { p.move(to: CGPoint(x: x + sx * l, y: y)); p.addLine(to: CGPoint(x: x, y: y)); p.addLine(to: CGPoint(x: x, y: y + sy * l)) } } } }
  /// bits: 1 left, 2 right, 4 top, 8 bottom, 0 the whole frame
  private func grip(_ p: CGPoint, _ f: CGRect) -> Int { let r = 34.0; var g = 0; if abs(p.x - f.minX) < r, abs(p.x - f.minX) <= abs(p.x - f.maxX) { g |= 1 } else if abs(p.x - f.maxX) < r { g |= 2 }; if abs(p.y - f.minY) < r, abs(p.y - f.minY) <= abs(p.y - f.maxY) { g |= 4 } else if abs(p.y - f.maxY) < r { g |= 8 }; return g }
  private func drag(_ s: CGRect, _ g: Int, _ dx: Double, _ dy: Double) { var x0 = s.minX, x1 = s.maxX, y0 = s.minY, y1 = s.maxY; let least = 0.05; if g == 0 { let a = min(1 - x1, max(-x0, dx)), b = min(1 - y1, max(-y0, dy)); x0 += a; x1 += a; y0 += b; y1 += b } else { if g & 1 != 0 { x0 = min(x1 - least, max(0, x0 + dx)) }; if g & 2 != 0 { x1 = max(x0 + least, min(1, x1 + dx)) }; if g & 4 != 0 { y0 = min(y1 - least, max(0, y0 + dy)) }; if g & 8 != 0 { y1 = max(y0 + least, min(1, y1 + dy)) }
      if ratio.value != nil { /* keep the shape: the opposite side stays where it is */ let k = s.height / s.width; var w = x1 - x0, h = y1 - y0; if g & 3 != 0 && g & 12 == 0 || g & 3 != 0 && w * k > h { h = w * k } else { w = h / k }; let mw = g & 1 != 0 ? x1 : g & 2 != 0 ? 1 - x0 : 1, mh = g & 4 != 0 ? y1 : g & 8 != 0 ? 1 - y0 : 1, f = min(1, mw / w, mh / h); w *= f; h *= f; if g & 1 != 0 { x0 = x1 - w } else if g & 2 != 0 { x1 = x0 + w } else { let c = min(1 - w / 2, max(w / 2, s.midX)); x0 = c - w / 2; x1 = c + w / 2 }; if g & 4 != 0 { y0 = y1 - h } else if g & 8 != 0 { y1 = y0 + h } else { let c = min(1 - h / 2, max(h / 2, s.midY)); y0 = c - h / 2; y1 = c + h / 2 } } }
    rect = Viewport.turn(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), photo.rot, Viewport.toSensor) } }
