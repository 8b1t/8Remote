import SwiftUI

/// The site and both apps share the same articles. Reading them never starts
/// a connection, asks for permission, or launches a browser.
private struct GuideArticle: Decodable {
    let title: String
    let intro: String
    let sections: [[String]]

    static let bundled: [String: GuideArticle] = {
        guard let url = Bundle.main.url(forResource: "Guide", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let articles = try? JSONDecoder().decode([String: GuideArticle].self, from: data)
        else { return [:] }
        return articles
    }()
}

private enum GuideTopic: String, Identifiable {
    case support, privacy
    var id: String { rawValue }
    var title: String { self == .privacy ? "Privacy policy" : "Help & support" }
    var icon: String { self == .privacy ? "hand.raised" : "questionmark.circle" }
    var page: URL { URL(string: "https://8b1t.github.io/8remote-site/\(rawValue).html")! }
}

struct EightRemoteHelpLinks: View {
    /// The Mac Host opens its counters from the same row.
    var diagnostics: Binding<Bool>? = nil
    @State private var topic: GuideTopic?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) { links }
            VStack(spacing: 4) { links }
        }
        .frame(maxWidth: .infinity)
        .sheet(item: $topic) { GuideSheet(topic: $0) }
    }

    @ViewBuilder private var links: some View {
        if let diagnostics {
            link("Diagnostics", icon: diagnostics.wrappedValue ? "chevron.down" : "chevron.right", id: "diagnostics") {
                diagnostics.wrappedValue.toggle()
            }
            .accessibilityValue(diagnostics.wrappedValue ? "Expanded" : "Collapsed")
        }
        ForEach([GuideTopic.support, .privacy]) { item in
            link(item.title, icon: item.icon, id: item.rawValue) { topic = item }
        }
    }

    private func link(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("8remote.\(id)")
    }
}

private struct GuideSheet: View {
    let topic: GuideTopic
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let guide = GuideArticle.bundled[topic.rawValue] {
                        Text(guide.intro).font(.headline)
                        ForEach(guide.sections.indices, id: \.self) { index in
                            let section = guide.sections[index]
                            if section.count == 2 {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(section[0]).font(.headline).accessibilityAddTraits(.isHeader)
                                    Text(section[1]).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Divider()
                    }
                    if topic == .support {
                        Link("Contact support on GitHub",
                             destination: URL(string: "https://github.com/8b1t/8Remote/issues/new/choose")!)
                    }
                    Link(destination: topic.page) {
                        Label("Open \(topic.title.lowercased()) online", systemImage: "arrow.up.right.square")
                    }
                    if topic == .privacy {
                        Link("Contact support", destination: GuideTopic.support.page)
                    }
                }
                .textSelection(.enabled)
                .padding(22)
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(topic.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 570, minHeight: 410, idealHeight: 610)
        #endif
    }
}
