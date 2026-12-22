import AudioReader
import ExportKit
import HNCore
import SwiftUI

struct ArticleReaderView: View {
    let story: Story
    let comments: [Comment]

    @Environment(AudioReaderController.self) private var audioReader
    @Environment(\.openURL) private var openURL
    @State private var epubURL: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(story.title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)

                if let domain = story.domain {
                    Text(domain)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // Placeholder body — binds to local Reader HTML / SwiftUI WebView(.webarchive) / PDFKit
                Text(story.textHTML ?? "Archived Reader Mode article content renders here with locally cached images, Dynamic Type (up to AX5), True Black OLED / Sepia themes, and Apple Pencil highlighting on iPhone Duo.")
                    .font(.body)
                    .lineSpacing(6)
            }
            .padding()
        }
        .toolbar {
            ToolbarItemGroup(placement: .secondaryAction) {
                Button {
                    audioReader.play(storyTitle: story.title, plainText: story.textHTML ?? story.title)
                } label: {
                    Label("Listen Offline", systemImage: "headphones")
                }

                if let epubURL {
                    ShareLink(item: epubURL) {
                        Label("Export to Apple Books (EPUB)", systemImage: "book")
                    }
                } else {
                    Button {
                        epubURL = try? EPUBBuilder().buildEPUB(
                            story: story,
                            articleHTML: story.textHTML ?? "<p>Offline article</p>",
                            comments: comments,
                            outputDirectory: FileManager.default.temporaryDirectory
                        )
                    } label: {
                        Label("Prepare Apple Books EPUB", systemImage: "book")
                    }
                }

                Button {
                    openURL(story.hackerNewsWebURL)
                } label: {
                    Label("Open in Safari to Vote / Reply", systemImage: "safari")
                }
            }
        }
    }
}
