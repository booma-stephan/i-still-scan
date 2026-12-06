import SwiftUI

struct SignaturePad: View {
    private static let size = CGSize(width: 350, height: 140)
    let actionTitle: String
    let saveTitle: String?
    let finish: (PageMarkup.Signature, Bool) -> Void
    let cancel: () -> Void
    @State private var strokes: [[PageMarkup.Point]]
    @State private var activeStroke: [PageMarkup.Point] = []
    @State private var saveForReuse = false

    init(initial: PageMarkup.Signature? = nil, actionTitle: String = "Use Signature", saveTitle: String? = nil,
         finish: @escaping (PageMarkup.Signature, Bool) -> Void, cancel: @escaping () -> Void) {
        self.actionTitle = actionTitle
        self.saveTitle = saveTitle
        self.finish = finish
        self.cancel = cancel
        _strokes = State(initialValue: initial?.drawing(in: Self.size, padding: 14) ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            Text("Draw Signature").font(ScanDeskStyle.heading)
            Canvas { graphics, _ in
                for stroke in strokes + [activeStroke] {
                    guard let first = stroke.first else { continue }
                    var path = Path()
                    path.move(to: first.cgPoint)
                    path.addLines(stroke.dropFirst().map(\.cgPoint))
                    graphics.stroke(path, with: .color(.black), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(width: Self.size.width, height: Self.size.height)
            .background(.white)
            .border(.secondary.opacity(0.35))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                let x = min(max(event.location.x, 0), Self.size.width)
                let y = min(max(event.location.y, 0), Self.size.height)
                activeStroke.append(PageMarkup.Point(x: x, y: y))
            }.onEnded { _ in
                if activeStroke.count > 1 { strokes.append(activeStroke) }
                activeStroke = []
            })
            .accessibilityLabel("Draw a signature with your pointer")
            if let saveTitle { Toggle(saveTitle, isOn: $saveForReuse) }
            HStack {
                Button("Clear") { strokes = []; activeStroke = [] }.disabled(strokes.isEmpty)
                Button("Undo Stroke") { if !strokes.isEmpty { strokes.removeLast() } }.disabled(strokes.isEmpty)
                Spacer()
                Button("Cancel", action: cancel)
                Button(actionTitle) {
                    if let signature = PageMarkup.Signature(drawing: strokes) { finish(signature, saveForReuse) }
                }
                .disabled(PageMarkup.Signature(drawing: strokes) == nil)
            }
        }
        .padding(ScanDeskStyle.standard)
    }
}
