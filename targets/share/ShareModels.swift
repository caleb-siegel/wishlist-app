import Foundation
import WidgetKit

// MARK: - Constants

enum ShareConstants {
    static let appGroupSuite = "group.com.calebsiegel.wishlist"
    static let authStorageKey = "wishlist_share_auth_session"
    static let widgetStorageKey = "wishlist_widget_snapshot"
}

// MARK: - Models

struct SharedAuthSession: Codable {
    let supabaseUrl: String
    let supabaseAnonKey: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Double
    let userId: String
    let userEmail: String?
    var refreshedByExtension: Bool?
    var updatedAt: String
}

struct ScrapedMetadata: Codable {
    let url: String?
    let title: String?
    let imageUrl: String?
    let approxPrice: Double?
    let currency: String?
}

enum PreferenceLevel: String, CaseIterable {
    case wouldLove = "would_love"
    case justAnIdea = "just_an_idea"
}

private struct SupabaseWishlist: Codable {
    let id: String
    let owner_user_id: String
    let name: String
}

private struct SupabaseRefreshResponse: Codable {
    let access_token: String
    let refresh_token: String
    let expires_at: Double?
    let expires_in: Double?
}

private struct CreateWishlistItemBody: Encodable {
    let wishlist_id: String
    let url: String
    let title: String
    let image_url: String?
    let approx_price: Double?
    let currency: String
    let notes: String?
    let preference_level: String
}

private struct WidgetOccasionSnapshot: Codable {
    let name: String
    let date: String
    let daysRemaining: Int
    let deepLink: String
}

private struct WidgetItemPreviewSnapshot: Codable {
    let title: String
    let price: String
    let deepLink: String
}

private struct WidgetDataSnapshot: Codable {
    let isLoggedIn: Bool
    let nextOccasion: WidgetOccasionSnapshot?
    var wishlistPreview: [WidgetItemPreviewSnapshot]?
    var updatedAt: String?
}

enum ShareAPIError: LocalizedError {
    case notSignedIn
    case sessionExpired
    case invalidURL
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Please open Gift Wishlist and sign in first."
        case .sessionExpired:
            return "Your session expired. Please open Gift Wishlist to sign back in."
        case .invalidURL:
            return "Please provide a valid product link starting with http:// or https://."
        case .serverError(let message):
            return message
        }
    }
}

// MARK: - Shared Session & API Client

final class ShareSupabaseClient {
    static let shared = ShareSupabaseClient()

    private let urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    func loadSession() -> SharedAuthSession? {
        guard let defaults = UserDefaults(suiteName: ShareConstants.appGroupSuite),
              let raw = defaults.string(forKey: ShareConstants.authStorageKey),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let session = try? JSONDecoder().decode(SharedAuthSession.self, from: data),
              !session.accessToken.isEmpty,
              !session.refreshToken.isEmpty else {
            return nil
        }
        return session
    }

    private func saveSession(_ session: SharedAuthSession) {
        guard let defaults = UserDefaults(suiteName: ShareConstants.appGroupSuite),
              let data = try? JSONEncoder().encode(session),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        defaults.set(json, forKey: ShareConstants.authStorageKey)
    }

    private func ensureFreshSession(forceRefresh: Bool = false) async throws -> SharedAuthSession {
        guard var session = loadSession() else {
            throw ShareAPIError.notSignedIn
        }

        let now = Date().timeIntervalSince1970
        let needsRefresh = forceRefresh || (session.expiresAt - now < 60)

        if !needsRefresh {
            return session
        }

        guard let endpoint = URL(string: "\(session.supabaseUrl)/auth/v1/token?grant_type=refresh_token") else {
            throw ShareAPIError.sessionExpired
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(session.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["refresh_token": session.refreshToken])

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let refreshed = try? JSONDecoder().decode(SupabaseRefreshResponse.self, from: data) else {
            throw ShareAPIError.sessionExpired
        }

        session.accessToken = refreshed.access_token
        session.refreshToken = refreshed.refresh_token
        if let expiresAt = refreshed.expires_at {
            session.expiresAt = expiresAt
        } else {
            session.expiresAt = Date().timeIntervalSince1970 + (refreshed.expires_in ?? 3600)
        }
        session.refreshedByExtension = true
        session.updatedAt = ISO8601DateFormatter().string(from: Date())
        saveSession(session)

        return session
    }

    // MARK: - Metadata Extraction (Edge Function + Direct Fallback)

    func fetchMetadata(for rawUrl: String) async -> ScrapedMetadata? {
        // 1. Try server-side Edge Function first (handles redirects, JSON-LD, retailer parsers)
        if let session = try? await ensureFreshSession(),
           let endpoint = URL(string: "\(session.supabaseUrl)/functions/v1/scrape-metadata") {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 7
            request.setValue(session.supabaseAnonKey, forHTTPHeaderField: "apikey")
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(["url": rawUrl])

            if let (data, response) = try? await urlSession.data(for: request),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let parsed = try? JSONDecoder().decode(ScrapedMetadata.self, from: data),
               (parsed.title != nil || parsed.imageUrl != nil || parsed.approxPrice != nil) {
                return parsed
            }
        }

        // 2. Fallback: lightweight direct HTML fetch in Swift
        return await fetchDirectHtmlMetadata(for: rawUrl)
    }

    private func fetchDirectHtmlMetadata(for rawUrl: String) async -> ScrapedMetadata? {
        guard let url = URL(string: rawUrl) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await urlSession.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }

        let finalUrl = response.url?.absoluteString ?? rawUrl
        let slice = data.prefix(256 * 1024)
        guard let html = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) else {
            return nil
        }

        let title =
            firstMetaValue(in: html, keys: ["og:title", "twitter:title"]) ??
            firstRegexCapture(in: html, pattern: "<title[^>]*>([^<]+)</title>")
        let rawImage = firstMetaValue(in: html, keys: ["og:image:secure_url", "og:image", "twitter:image"])
        let imageUrl = resolveImageUrl(rawImage, relativeTo: finalUrl)

        var price: Double? = nil
        if let metaPrice = firstMetaValue(in: html, keys: ["product:price:amount", "og:price:amount"]) {
            price = parsePrice(metaPrice)
        }
        if price == nil,
           let jsonPrice = firstRegexCapture(in: html, pattern: "\"price\"\\s*:\\s*[\"']?([0-9]+(?:\\.[0-9]{2})?)[\"']?") {
            price = parsePrice(jsonPrice)
        }

        let currency = firstMetaValue(in: html, keys: ["product:price:currency", "og:price:currency"])?.uppercased() ?? "USD"

        return ScrapedMetadata(
            url: finalUrl,
            title: title.map(decodeHtmlEntities),
            imageUrl: imageUrl,
            approxPrice: price,
            currency: currency
        )
    }

    // MARK: - Save Item to Wishlist

    func saveWishlistItem(
        url: String,
        title: String,
        imageUrl: String?,
        approxPrice: Double?,
        currency: String,
        notes: String?,
        preferenceLevel: PreferenceLevel
    ) async throws {
        do {
            let session = try await ensureFreshSession(forceRefresh: false)
            try await performSave(
                session: session,
                url: url,
                title: title,
                imageUrl: imageUrl,
                approxPrice: approxPrice,
                currency: currency,
                notes: notes,
                preferenceLevel: preferenceLevel
            )
        } catch ShareAPIError.sessionExpired {
            // Retry once with a forced token refresh in case access_token was revoked early
            let refreshed = try await ensureFreshSession(forceRefresh: true)
            try await performSave(
                session: refreshed,
                url: url,
                title: title,
                imageUrl: imageUrl,
                approxPrice: approxPrice,
                currency: currency,
                notes: notes,
                preferenceLevel: preferenceLevel
            )
        }

        updateWidgetPreviewWithNewItem(title: title, price: approxPrice)
    }

    private func performSave(
        session: SharedAuthSession,
        url: String,
        title: String,
        imageUrl: String?,
        approxPrice: Double?,
        currency: String,
        notes: String?,
        preferenceLevel: PreferenceLevel
    ) async throws {
        let wishlistId = try await getOrCreateDefaultWishlistId(session: session)

        guard let endpoint = URL(string: "\(session.supabaseUrl)/rest/v1/wishlist_items") else {
            throw ShareAPIError.serverError("Invalid Supabase endpoint.")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue(session.supabaseAnonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("return=minimal", forHTTPHeaderField: "Prefer")

        let payload = CreateWishlistItemBody(
            wishlist_id: wishlistId,
            url: url,
            title: title,
            image_url: imageUrl?.isEmpty == false ? imageUrl : nil,
            approx_price: approxPrice,
            currency: currency.isEmpty ? "USD" : currency,
            notes: notes?.isEmpty == false ? notes : nil,
            preference_level: preferenceLevel.rawValue
        )
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ShareAPIError.serverError("No response from server.")
        }

        if http.statusCode == 401 {
            throw ShareAPIError.sessionExpired
        }

        guard (200...299).contains(http.statusCode) else {
            let bodyText = String(data: data, encoding: .utf8) ?? "Could not save item."
            throw ShareAPIError.serverError("Save failed (\(http.statusCode)): \(bodyText)")
        }
    }

    private func getOrCreateDefaultWishlistId(session: SharedAuthSession) async throws -> String {
        guard let getUrl = URL(
            string: "\(session.supabaseUrl)/rest/v1/wishlists?owner_user_id=eq.\(session.userId)&order=created_at.asc&limit=1"
        ) else {
            throw ShareAPIError.serverError("Invalid wishlist query URL.")
        }

        var getRequest = URLRequest(url: getUrl)
        getRequest.httpMethod = "GET"
        getRequest.setValue(session.supabaseAnonKey, forHTTPHeaderField: "apikey")
        getRequest.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: getRequest)
        guard let http = response as? HTTPURLResponse else {
            throw ShareAPIError.serverError("Could not reach server.")
        }

        if http.statusCode == 401 {
            throw ShareAPIError.sessionExpired
        }

        if (200...299).contains(http.statusCode),
           let lists = try? JSONDecoder().decode([SupabaseWishlist].self, from: data),
           let first = lists.first {
            return first.id
        }

        // No default wishlist yet — create one
        guard let postUrl = URL(string: "\(session.supabaseUrl)/rest/v1/wishlists") else {
            throw ShareAPIError.serverError("Invalid wishlist create URL.")
        }

        var postRequest = URLRequest(url: postUrl)
        postRequest.httpMethod = "POST"
        postRequest.setValue(session.supabaseAnonKey, forHTTPHeaderField: "apikey")
        postRequest.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        postRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        postRequest.setValue("return=representation", forHTTPHeaderField: "Prefer")
        postRequest.httpBody = try JSONEncoder().encode([
            "owner_user_id": session.userId,
            "name": "My Wishlist",
        ])

        let (createData, createResp) = try await urlSession.data(for: postRequest)
        guard let createHttp = createResp as? HTTPURLResponse,
              (200...299).contains(createHttp.statusCode),
              let created = try? JSONDecoder().decode([SupabaseWishlist].self, from: createData),
              let wishlist = created.first else {
            throw ShareAPIError.serverError("Could not access or create your default wishlist.")
        }

        return wishlist.id
    }

    // MARK: - WidgetKit Sync

    private func updateWidgetPreviewWithNewItem(title: String, price: Double?) {
        guard let defaults = UserDefaults(suiteName: ShareConstants.appGroupSuite) else { return }

        var snapshot: WidgetDataSnapshot
        if let raw = defaults.string(forKey: ShareConstants.widgetStorageKey),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(WidgetDataSnapshot.self, from: data) {
            snapshot = decoded
        } else {
            snapshot = WidgetDataSnapshot(
                isLoggedIn: true,
                nextOccasion: nil,
                wishlistPreview: [],
                updatedAt: ISO8601DateFormatter().string(from: Date())
            )
        }

        let formattedPrice = price.map { String(format: "$%.2f", $0) } ?? ""
        let newPreview = WidgetItemPreviewSnapshot(
            title: title,
            price: formattedPrice,
            deepLink: "wishlist://my-list"
        )

        var previews = snapshot.wishlistPreview ?? []
        previews.insert(newPreview, at: 0)
        snapshot.wishlistPreview = Array(previews.prefix(3))
        snapshot.updatedAt = ISO8601DateFormatter().string(from: Date())

        if let encoded = try? JSONEncoder().encode(snapshot),
           let jsonString = String(data: encoded, encoding: .utf8) {
            defaults.set(jsonString, forKey: ShareConstants.widgetStorageKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    // MARK: - HTML Regex Helpers

    private func firstMetaValue(in html: String, keys: [String]) -> String? {
        for key in keys {
            let escaped = NSRegularExpression.escapedPattern(for: key)
            let p1 = "<meta[^>]+(?:property|name)=[\"']\(escaped)[\"'][^>]+content=[\"']([^\"']+)[\"']"
            let p2 = "<meta[^>]+content=[\"']([^\"']+)[\"'][^>]+(?:property|name)=[\"']\(escaped)[\"']"
            if let value = firstRegexCapture(in: html, pattern: p1) ?? firstRegexCapture(in: html, pattern: p2) {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resolveImageUrl(_ raw: String?, relativeTo pageUrl: String) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("//") {
            return "https:\(raw)"
        }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return raw
        }
        if let base = URL(string: pageUrl), let resolved = URL(string: raw, relativeTo: base) {
            return resolved.absoluteURL.absoluteString
        }
        return nil
    }

    private func parsePrice(_ raw: String) -> Double? {
        let cleaned = raw.replacingOccurrences(of: ",", with: "")
        guard let numberStr = firstRegexCapture(in: cleaned, pattern: "([0-9]+(?:\\.[0-9]{1,2})?)"),
              let val = Double(numberStr),
              val > 0, val < 1_000_000 else {
            return nil
        }
        return val
    }

    private func decodeHtmlEntities(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

