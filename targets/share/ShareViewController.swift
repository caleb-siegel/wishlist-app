import ObjectiveC
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - ViewModel

@MainActor
final class ShareViewModel: ObservableObject {
    @Published var isSignedIn: Bool = false
    @Published var isLoadingSharePayload: Bool = true
    @Published var isExtractingMetadata: Bool = false
    @Published var isSaving: Bool = false
    @Published var didSaveSuccessfully: Bool = false
    @Published var errorMessage: String?

    @Published var urlString: String = ""
    @Published var title: String = ""
    @Published var imageUrl: String = ""
    @Published var priceText: String = ""
    @Published var currency: String = "USD"
    @Published var preferenceLevel: PreferenceLevel = .wouldLove
    @Published var notes: String = ""

    private var onComplete: (() -> Void)?
    private var onOpenApp: ((String) -> Void)?

    var domainLabel: String? {
        guard let host = URL(string: urlString)?.host else { return nil }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    var canSave: Bool {
        !isSaving &&
        !didSaveSuccessfully &&
        isValidHttpUrl(urlString) &&
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func configure(
        extensionContext: NSExtensionContext?,
        onComplete: @escaping () -> Void,
        onOpenApp: @escaping (String) -> Void
    ) {
        self.onComplete = onComplete
        self.onOpenApp = onOpenApp
        self.isSignedIn = ShareSupabaseClient.shared.loadSession() != nil

        Task {
            await loadSharedContent(from: extensionContext)
        }
    }

    func cancel() {
        onComplete?()
    }

    func openHostAppToSignIn() {
        var target = "wishlist://my-list"
        if isValidHttpUrl(urlString) {
            var components = URLComponents()
            components.scheme = "wishlist"
            components.host = "add-item"
            components.queryItems = [URLQueryItem(name: "url", value: urlString)]
            if let built = components.url?.absoluteString {
                target = built
            }
        }
        onOpenApp?(target)
        onComplete?()
    }

    func save() {
        guard canSave else {
            if !isValidHttpUrl(urlString) {
                errorMessage = "Please enter a valid product link starting with https://."
            } else if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorMessage = "Please add a title for this item."
            }
            return
        }

        errorMessage = nil
        isSaving = true

        let trimmedUrl = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedImage = imageUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPrice = parsePriceInput(priceText)

        Task {
            do {
                try await ShareSupabaseClient.shared.saveWishlistItem(
                    url: trimmedUrl,
                    title: trimmedTitle,
                    imageUrl: trimmedImage.isEmpty ? nil : trimmedImage,
                    approxPrice: parsedPrice,
                    currency: currency,
                    notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
                    preferenceLevel: preferenceLevel
                )

                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)

                isSaving = false
                didSaveSuccessfully = true

                try? await Task.sleep(nanoseconds: 750_000_000)
                onComplete?()
            } catch {
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.error)

                isSaving = false
                if case ShareAPIError.notSignedIn = error {
                    isSignedIn = false
                } else if case ShareAPIError.sessionExpired = error {
                    isSignedIn = false
                }
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Extract Shared Payload

    private func loadSharedContent(from context: NSExtensionContext?) async {
        defer { isLoadingSharePayload = false }

        guard let items = context?.inputItems as? [NSExtensionItem], !items.isEmpty else {
            return
        }

        var foundUrl: String?
        var fallbackTitle: String?

        for item in items {
            if fallbackTitle == nil, let attrTitle = item.attributedTitle?.string.trimmingCharacters(in: .whitespacesAndNewlines), !attrTitle.isEmpty {
                fallbackTitle = attrTitle
            }

            guard let providers = item.attachments else { continue }

            // Pass 1: Look for direct URL attachments first
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                if let url = await loadUrl(from: provider, typeIdentifier: UTType.url.identifier),
                   isValidHttpUrl(url) {
                    foundUrl = url
                    break
                }
            }

            // Pass 2: Look for Safari webpage property list
            if foundUrl == nil {
                for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) {
                    if let (pageUrl, pageTitle) = await loadPropertyList(from: provider) {
                        if let pageUrl, isValidHttpUrl(pageUrl) {
                            foundUrl = pageUrl
                        }
                        if fallbackTitle == nil, let pageTitle, !pageTitle.isEmpty {
                            fallbackTitle = pageTitle
                        }
                    }
                }
            }

            // Pass 3: Look for plain text (Amazon, Target, Instagram, TikTok often share text + URL)
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                if let text = await loadText(from: provider) {
                    if foundUrl == nil, let extracted = extractFirstHttpUrl(from: text) {
                        foundUrl = extracted
                    }
                    if fallbackTitle == nil {
                        let cleaned = extractFallbackTitle(from: text)
                        if !cleaned.isEmpty {
                            fallbackTitle = cleaned
                        }
                    }
                }
            }

            if foundUrl != nil { break }
        }

        if let foundUrl {
            urlString = foundUrl
        }
        if let fallbackTitle, title.isEmpty {
            title = fallbackTitle
        }

        if let targetUrl = foundUrl, isSignedIn {
            isExtractingMetadata = true
            let metadata = await ShareSupabaseClient.shared.fetchMetadata(for: targetUrl)
            isExtractingMetadata = false

            if let metadata {
                if let resolvedUrl = metadata.url, isValidHttpUrl(resolvedUrl) {
                    urlString = resolvedUrl
                }
                if let scrapedTitle = metadata.title, !scrapedTitle.isEmpty,
                   (title.isEmpty || title == fallbackTitle) {
                    title = scrapedTitle
                }
                if let scrapedImage = metadata.imageUrl, !scrapedImage.isEmpty {
                    imageUrl = scrapedImage
                }
                if let scrapedPrice = metadata.approxPrice, priceText.isEmpty {
                    priceText = String(format: "%.2f", scrapedPrice)
                }
                if let scrapedCurrency = metadata.currency, !scrapedCurrency.isEmpty {
                    currency = scrapedCurrency
                }
            }
        }
    }

    private func loadUrl(from provider: NSItemProvider, typeIdentifier: String) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url.absoluteString)
                } else if let nsUrl = item as? NSURL, let str = nsUrl.absoluteString {
                    continuation.resume(returning: str)
                } else if let str = item as? String {
                    continuation.resume(returning: str)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    continuation.resume(returning: str)
                } else if let nsStr = item as? NSString {
                    continuation.resume(returning: nsStr as String)
                } else if let url = item as? URL {
                    continuation.resume(returning: url.absoluteString)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadPropertyList(from provider: NSItemProvider) async -> (String?, String?)? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier, options: nil) { item, _ in
                guard let dict = item as? [String: Any],
                      let results = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any] else {
                    continuation.resume(returning: nil)
                    return
                }
                let pageUrl = results["url"] as? String ?? results["URL"] as? String
                let pageTitle = results["title"] as? String
                continuation.resume(returning: (pageUrl, pageTitle))
            }
        }
    }

    // MARK: - String & Validation Helpers

    private func isValidHttpUrl(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            return false
        }
        return true
    }

    private func extractFirstHttpUrl(from text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            if let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url.absoluteString
            }
        }
        return nil
    }

    private func extractFallbackTitle(from text: String) -> String {
        var remaining = text
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let matches = detector.matches(in: text, options: [], range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                if let range = Range(match.range, in: remaining) {
                    remaining.removeSubrange(range)
                }
            }
        }
        let cleaned = remaining
            .replacingOccurrences(of: "Check out this product!", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "Check this out:", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "Check out", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))

        if cleaned.count > 120 {
            return String(cleaned.prefix(117)).trimmingCharacters(in: .whitespaces) + "..."
        }
        return cleaned
    }

    private func parsePriceInput(_ input: String) -> Double? {
        let filtered = input.filter { $0.isNumber || $0 == "." }
        guard !filtered.isEmpty, let value = Double(filtered), value > 0 else {
            return nil
        }
        return value
    }
}

// MARK: - SwiftUI Sheet View

struct ShareExtensionView: View {
    @ObservedObject var viewModel: ShareViewModel
    @FocusState private var focusedField: Field?

    private enum Field {
        case title, price, notes, url
    }

    private let indigo = Color(red: 79 / 255, green: 70 / 255, blue: 229 / 255)
    private let rose = Color(red: 236 / 255, green: 72 / 255, blue: 153 / 255)
    private let amber = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255)

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.didSaveSuccessfully {
                    savedConfirmationView
                } else if !viewModel.isSignedIn {
                    signedOutView
                } else {
                    formContentView
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Add to Wishlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        viewModel.cancel()
                    }
                    .disabled(viewModel.isSaving)
                }

                if viewModel.isSignedIn && !viewModel.didSaveSuccessfully {
                    ToolbarItem(placement: .confirmationAction) {
                        if viewModel.isSaving {
                            ProgressView()
                        } else {
                            Button("Save") {
                                focusedField = nil
                                viewModel.save()
                            }
                            .fontWeight(.semibold)
                            .disabled(!viewModel.canSave)
                        }
                    }
                }
            }
        }
        .tint(indigo)
    }

    // MARK: - Form Content

    private var formContentView: some View {
        ScrollView {
            VStack(spacing: 16) {
                productPreviewCard

                if let error = viewModel.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                        Text(error)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.leading)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                detailsCard

                preferenceCard

                notesCard

                Button(action: {
                    focusedField = nil
                    viewModel.save()
                }) {
                    HStack(spacing: 8) {
                        if viewModel.isSaving {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "gift.fill")
                            Text("Save to Wishlist")
                                .fontWeight(.semibold)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(viewModel.canSave ? indigo : indigo.opacity(0.45))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .disabled(!viewModel.canSave)
                .padding(.top, 4)
            }
            .padding(16)
        }
    }

    // MARK: - Preview Header Card

    private var productPreviewCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(indigo.opacity(0.1))

                if let imgUrl = URL(string: viewModel.imageUrl), !viewModel.imageUrl.isEmpty {
                    AsyncImage(url: imgUrl) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        case .failure:
                            Image(systemName: "gift.fill")
                                .font(.title2)
                                .foregroundColor(indigo)
                        case .empty:
                            ProgressView()
                        @unknown default:
                            Image(systemName: "gift.fill")
                                .foregroundColor(indigo)
                        }
                    }
                } else if viewModel.isExtractingMetadata || viewModel.isLoadingSharePayload {
                    ProgressView()
                } else {
                    Image(systemName: "gift.fill")
                        .font(.title2)
                        .foregroundColor(indigo)
                }
            }
            .frame(width: 68, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 6) {
                if let domain = viewModel.domainLabel {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                            .font(.caption2)
                        Text(domain)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundColor(indigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(indigo.opacity(0.12))
                    .clipShape(Capsule())
                }

                if viewModel.isExtractingMetadata || viewModel.isLoadingSharePayload {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.75)
                        Text("Fetching product details...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else if !viewModel.title.isEmpty {
                    Text(viewModel.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .foregroundColor(.primary)
                } else {
                    Text("Ready to save to your wishlist")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Title, Price & Link Card

    private var detailsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Title *")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                TextField("e.g. Wireless Headphones", text: $viewModel.title)
                    .focused($focusedField, equals: .title)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Approx. Price ($ USD)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                HStack(spacing: 6) {
                    Text("$")
                        .foregroundColor(.secondary)
                    TextField("49.99", text: $viewModel.priceText)
                        .keyboardType(.decimalPad)
                        .focused($focusedField, equals: .price)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(uiColor: .tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            if viewModel.urlString.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Product Link *")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    TextField("https://...", text: $viewModel.urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .url)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: .tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Preference Toggle

    private var preferenceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("How much do you want this?")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)

            HStack(spacing: 10) {
                preferenceOption(
                    level: .wouldLove,
                    emoji: "❤️",
                    title: "Would love",
                    subtitle: "Top priority",
                    accentColor: rose
                )

                preferenceOption(
                    level: .justAnIdea,
                    emoji: "💡",
                    title: "Just an idea",
                    subtitle: "Casual suggestion",
                    accentColor: amber
                )
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func preferenceOption(
        level: PreferenceLevel,
        emoji: String,
        title: String,
        subtitle: String,
        accentColor: Color
    ) -> some View {
        let isSelected = viewModel.preferenceLevel == level
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                viewModel.preferenceLevel = level
            }
        } label: {
            HStack(spacing: 8) {
                Text(emoji)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.bold))
                        .foregroundColor(isSelected ? accentColor : .primary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(isSelected ? accentColor.opacity(0.12) : Color(uiColor: .tertiarySystemGroupedBackground))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(isSelected ? accentColor : Color.clear, lineWidth: 1.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Notes Card

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notes (Size, Color, Details)")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            TextField(
                "e.g. Size Medium, Matte Black",
                text: $viewModel.notes,
                axis: .vertical
            )
            .lineLimit(2...4)
            .focused($focusedField, equals: .notes)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(uiColor: .tertiarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Signed Out State

    private var signedOutView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 44))
                .foregroundColor(indigo)

            Text("Sign in to Gift Wishlist")
                .font(.title3.weight(.bold))

            Text("Open Gift Wishlist once to sign in, then you can save items directly from any shopping app.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            Button {
                viewModel.openHostAppToSignIn()
            } label: {
                Text("Open Gift Wishlist")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(indigo)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 24)
            .padding(.top, 4)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Saved Confirmation State

    private var savedConfirmationView: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.15))
                    .frame(width: 76, height: 76)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44))
                    .foregroundColor(.green)
            }

            Text("Saved to Wishlist!")
                .font(.title3.weight(.bold))

            Text(viewModel.title)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - UIKit Extension Entry Point

class ShareViewController: UIViewController {
    private let viewModel = ShareViewModel()

    override func viewDidLoad() {
        super.viewDidLoad()

        viewModel.configure(
            extensionContext: extensionContext,
            onComplete: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onOpenApp: { [weak self] urlString in
                self?.openHostApp(urlString: urlString)
            }
        )

        let hostingController = UIHostingController(rootView: ShareExtensionView(viewModel: viewModel))
        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hostingController.view)

        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        hostingController.didMove(toParent: self)
    }

    private func openHostApp(urlString: String) {
        guard let url = URL(string: urlString) else { return }

        // Dynamic responder-chain dispatch avoids NS_EXTENSION_UNAVAILABLE_IOS compile errors
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector) {
                typealias OpenFunc = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                if let method = class_getMethodImplementation(type(of: current), selector) {
                    let open = unsafeBitCast(method, to: OpenFunc.self)
                    open(current, selector, url as NSURL, NSDictionary(), nil)
                    return
                }
            }
            responder = current.next
        }

        extensionContext?.open(url, completionHandler: nil)
    }
}
