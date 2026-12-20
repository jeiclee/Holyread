import SwiftUI

struct ArticleImageGallery: View {
    let articleID: Int
    let images: [ArticleImageSource]
    let baseURL: URL
    @State private var selection: SelectedImage?

    private struct SelectedImage: Identifiable {
        let id: Int
        let image: CGImage
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            Text("正文图片")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(images.enumerated()), id: \.offset) { index, source in
                ArticleImageRow(source: source, index: index + 1) {
                    try await ArticleImageLoader.shared.load(articleID: articleID, source: source, baseURL: baseURL)
                } open: { image in
                    selection = SelectedImage(id: index, image: image)
                }
                .id(source)
            }
        }
        .fullScreenCover(item: $selection) { selection in
            ArticleImageViewer(image: selection.image)
        }
    }
}

private struct ArticleImageRow: View {
    let source: ArticleImageSource
    let index: Int
    let load: () async throws -> CGImage
    let open: (CGImage) -> Void
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Button {
                    open(image)
                } label: {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 600)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看第 \(index) 张正文图片")
                .accessibilityIdentifier("article-image-\(index)")
            } else if failed {
                Label("图片无法加载", systemImage: "photo.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 72)
                    .accessibilityIdentifier("article-image-failed-\(index)")
            } else {
                ProgressView()
                    .accessibilityLabel("正在加载图片")
                    .frame(maxWidth: .infinity, minHeight: 112)
            }
        }
        .background(ReaderStyle.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: source) {
            image = nil
            failed = false
            do {
                let loaded = try await load()
                try Task.checkCancellation()
                image = loaded
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct ArticleImageViewer: View {
    let image: CGImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZoomableArticleImage(image: image)
                .background(.black)
                .accessibilityLabel("正文图片大图")
                .accessibilityIdentifier("article-image-fullscreen")
                .navigationTitle("正文图片")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                            .accessibilityIdentifier("close-article-image")
                    }
                }
        }
    }
}

private struct ZoomableArticleImage: UIViewRepresentable {
    let image: CGImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.delegate = context.coordinator
        scroll.backgroundColor = .black
        let view = context.coordinator.imageView
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            view.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            view.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            view.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        view.image = UIImage(cgImage: image)
        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {}

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    }
}
