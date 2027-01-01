import SwiftUI
import UIKit

enum AppTheme {
    // Crisp pure-white canvas in light mode (matching Celine Nguyen's Montaigne aesthetic)
    static let paperBackground = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1.0)
            : UIColor.white
    })

    static let cardSurface = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1.0)
            : UIColor.white
    })

    static let subtleSurface = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.07)
            : UIColor(white: 0.0, alpha: 0.035)
    })

    static let subtleBorder = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.12)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    static let primaryInk = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)
            : UIColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1.0)
    })

    static let secondaryInk = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.64, green: 0.64, blue: 0.68, alpha: 1.0)
            : UIColor(red: 0.48, green: 0.48, blue: 0.52, alpha: 1.0)
    })

    static let tertiaryInk = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.45, green: 0.45, blue: 0.49, alpha: 1.0)
            : UIColor(red: 0.66, green: 0.66, blue: 0.70, alpha: 1.0)
    })

    static let accentTerracotta = Color(red: 0.76, green: 0.34, blue: 0.28)
    static let accentSage = Color(red: 0.28, green: 0.50, blue: 0.40)

    // Clean modern sans-serif for UI chrome & titles (matching Celine's Montaigne)
    static func uiTitle(_ size: CGFloat = 26, weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    // Refined editorial serif reserved for quotes, article reading, and Hobonichi calendar headers
    static func serifTitle(_ size: CGFloat = 22, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func serifBody(_ size: CGFloat = 17) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }

    static func stationeryHeader(_ size: CGFloat = 18) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }
}

// MARK: - Color & Luminous Emergence-Style Pastel Washes

extension Color {
    init(hex: String) {
        let (r, g, b) = Self.rgbComponents(from: hex)
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    static func rgbComponents(from hex: String) -> (Double, Double, Double) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6, 8:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (176, 186, 204)
        }
        return (Double(r) / 255.0, Double(g) / 255.0, Double(b) / 255.0)
    }

    /// Produces a luminous, editorial pastel wash directly from a k-means hex color
    /// (blending toward pure white in light mode, or deep atmospheric tone in dark mode)
    /// matching Celine's Diary Day Detail, Issue Playlist, and Emergence-inspired Quotes scroll.
    static func luminousWash(hex: String, intensity: Double = 0.28) -> Color {
        let (r, g, b) = rgbComponents(from: hex)
        let uiColor = UIColor { trait in
            var h: CGFloat = 0
            var s: CGFloat = 0
            var br: CGFloat = 0
            var a: CGFloat = 1
            UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &br, alpha: &a)

            if trait.userInterfaceStyle == .dark {
                let darkSat = min(0.55, max(0.14, s * 0.7))
                let darkBri = min(0.28, max(0.11, 0.14 + CGFloat(intensity) * 0.26))
                return UIColor(hue: h, saturation: darkSat, brightness: darkBri, alpha: 1)
            } else {
                // Keep hue vivid enough to feel like Emergence's color bands, never muddy
                let targetSat: CGFloat = s < 0.08
                    ? s * 0.6
                    : min(0.42, max(0.14, s * CGFloat(intensity * 1.65)))
                let targetBri: CGFloat = min(0.985, max(0.88, 1.0 - CGFloat(intensity) * 0.24))
                return UIColor(hue: h, saturation: targetSat, brightness: targetBri, alpha: 1)
            }
        }
        return Color(uiColor: uiColor)
    }

    /// Full-bleed vertical gradient for Issue Playlists, Diary Days, and the Quotes Browser.
    static func emergenceBackdrop(primaryHex: String, secondaryHex: String? = nil, strong: Bool = false) -> LinearGradient {
        let top = Color.luminousWash(hex: primaryHex, intensity: strong ? 0.34 : 0.28)
        let mid = Color.luminousWash(hex: secondaryHex ?? primaryHex, intensity: strong ? 0.22 : 0.16)
        let bottom = Color.luminousWash(hex: primaryHex, intensity: strong ? 0.16 : 0.08)
        return LinearGradient(
            colors: [top, mid, bottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - Date & Domain Formatting

extension Date {
    var diaryDayKey: String {
        DateFormatters.dayKey.string(from: self)
    }
}

enum DateFormatters {
    static let dayKey: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let diaryHeader: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMMM d"
        return f
    }()

    static let weekdayFull: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEEE"
        return f
    }()

    static let monthYear: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMMM d"
        return f
    }()

    static let shortDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()

    static func relativeSavedLabel(for date: Date) -> String {
        let cal = Calendar.current
        let seconds = Date().timeIntervalSince(date)
        if seconds < 120 { return "just now" }
        if cal.isDateInToday(date) { return "today" }
        if cal.isDateInYesterday(date) { return "yesterday" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: Date())).day,
           days > 1 && days < 7 {
            let f = DateFormatter()
            f.dateFormat = "EEE"
            return "last \(f.string(from: date))"
        }
        return shortDate.string(from: date)
    }

    static func shortDisplayURL(_ raw: String?) -> (host: String, path: String)? {
        guard let raw, let url = URL(string: raw), let host = url.host else { return nil }
        let cleanHost = host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let path = url.path == "/" ? "" : url.path
        return (cleanHost, path)
    }
}

// MARK: - Local Cover Store & Cover Image View

enum LocalCoverStore {
    static func resolveLocalFileURL(from urlString: String?) -> URL? {
        guard let urlString, !urlString.isEmpty else { return nil }
        if urlString.hasPrefix("http://") || urlString.hasPrefix("https://") {
            return nil
        }

        if let url = URL(string: urlString), url.isFileURL {
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            let filename = url.lastPathComponent
            if !filename.isEmpty,
               let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let relocated = docs.appendingPathComponent("Covers", isDirectory: true).appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: relocated.path) {
                    return relocated
                }
            }
        }

        if !urlString.contains("://"),
           let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let direct = docs.appendingPathComponent("Covers", isDirectory: true).appendingPathComponent(urlString)
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
        }
        return nil
    }

    static func loadLocalImage(from urlString: String?) -> UIImage? {
        guard let fileURL = resolveLocalFileURL(from: urlString) else { return nil }
        return UIImage(contentsOfFile: fileURL.path)
    }
}

struct MontaigneCoverImage<Placeholder: View>: View {
    let urlString: String?
    let contentMode: ContentMode
    @ViewBuilder let placeholder: () -> Placeholder

    init(
        urlString: String?,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urlString = urlString
        self.contentMode = contentMode
        self.placeholder = placeholder
    }

    var body: some View {
        if let localImage = LocalCoverStore.loadLocalImage(from: urlString) {
            Image(uiImage: localImage)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        } else if let urlString, let url = URL(string: urlString), !url.isFileURL {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                } else {
                    placeholder()
                }
            }
        } else {
            placeholder()
        }
    }
}

// MARK: - Signature Montaigne Visual Components

/// Floating frosted-glass circular button matching Celine's iOS 26 Liquid Glass chrome
struct GlassCircleButton: View {
    let systemName: String
    var size: CGFloat = 40
    var iconSize: CGFloat = 16
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(AppTheme.primaryInk)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.65), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }
}

/// Fanned 3-cover magazine artwork stack with overlapping circular publication badge
/// (seen on Explore's Continue Reading card and the Issue Playlist hero header)
struct FannedIssueCoverStack: View {
    let issue: IssuePlaylist
    var size: CGFloat = 56

    private var coverURLs: [String] {
        var urls: [String] = []
        if let main = issue.coverImageURL, !main.isEmpty {
            urls.append(main)
        }
        for article in issue.sortedArticles {
            if let c = article.coverImageURL, !c.isEmpty, !urls.contains(c) {
                urls.append(c)
                if urls.count >= 3 { break }
            }
        }
        return urls
    }

    var body: some View {
        let radius = size * 0.16
        ZStack {
            // Back-left tilted card
            coverTile(url: coverURLs.dropFirst().first ?? coverURLs.first, tintOffset: 0.65)
                .frame(width: size * 0.88, height: size * 0.88)
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .rotationEffect(.degrees(-8))
                .offset(x: -size * 0.10, y: -size * 0.02)

            // Back-right tilted card
            coverTile(url: coverURLs.dropFirst(2).first ?? coverURLs.first, tintOffset: 0.45)
                .frame(width: size * 0.88, height: size * 0.88)
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .rotationEffect(.degrees(7))
                .offset(x: size * 0.10, y: size * 0.01)

            // Front centered cover
            coverTile(url: coverURLs.first, tintOffset: 0.85)
                .frame(width: size * 0.90, height: size * 0.90)
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .shadow(color: .black.opacity(0.16), radius: size * 0.10, y: size * 0.05)

            // Overlapping circular publication badge (bottom-left)
            if let pub = issue.publication {
                ZStack {
                    Circle()
                        .fill(Color(hex: pub.accentHex))
                    if let avatarURL = pub.resolvedAvatarURL {
                        AsyncImage(url: avatarURL) { phase in
                            if case .success(let img) = phase {
                                img.resizable().scaledToFill()
                            } else {
                                pubMonogram(pub)
                            }
                        }
                    } else {
                        pubMonogram(pub)
                    }
                }
                .frame(width: size * 0.46, height: size * 0.46)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: max(1.5, size * 0.028)))
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                .offset(x: -size * 0.36, y: size * 0.12)
            }
        }
        .frame(width: size * 1.15, height: size * 1.05)
    }

    private func coverTile(url: String?, tintOffset: Double) -> some View {
        MontaigneCoverImage(urlString: url) {
            LinearGradient(
                colors: [
                    Color(hex: issue.accentHex).opacity(tintOffset),
                    Color(hex: issue.accentHex).opacity(tintOffset * 0.55)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func pubMonogram(_ pub: Publication) -> some View {
        Text(String(pub.shortName.prefix(3)).uppercased())
            .font(.system(size: max(8, size * 0.13), weight: .bold, design: .serif))
            .foregroundStyle(.white)
            .minimumScaleFactor(0.6)
            .padding(2)
    }
}

/// Renders a clean formatted URL line like `nybooks.com` (medium dark) + `/articles/2026/...` (muted),
/// or a clean `SFPL · p. 14` badge for offline Flipster magazine articles.
struct FormattedSourceURLLine: View {
    let urlString: String?

    var body: some View {
        if let raw = urlString,
           (raw.lowercased().contains("ezproxy.sfpl.org") || raw.lowercased().hasPrefix("sfpl://")) {
            let page = FlipsterImportService.startPageNumber(from: raw)
            (
                Text("SFPL Magazine")
                    .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                + Text(" · p. \(page)")
                    .foregroundStyle(AppTheme.secondaryInk.opacity(0.75))
            )
            .font(.caption)
            .lineLimit(1)
        } else if let parts = DateFormatters.shortDisplayURL(urlString) {
            (
                Text(parts.host)
                    .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                + Text(parts.path)
                    .foregroundStyle(AppTheme.secondaryInk.opacity(0.75))
            )
            .font(.caption)
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }
}

// MARK: - Reliable Left-to-Right Swipe Back (Even with Hidden Navigation Bars on iOS 17–27)

private struct SwipeBackModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(InteractivePopGestureEnabler())
    }
}

private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EnablerVC {
        EnablerVC()
    }

    func updateUIViewController(_ uiViewController: EnablerVC, context: Context) {
        uiViewController.enablePopGesture()
    }

    final class EnablerVC: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enablePopGesture()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enablePopGesture()
        }

        func enablePopGesture() {
            guard let nav = navigationController else { return }
            nav.interactivePopGestureRecognizer?.isEnabled = true
            nav.interactivePopGestureRecognizer?.delegate = nav
            if nav.responds(to: Selector(("interactiveContentPopGestureRecognizer"))),
               let contentPop = nav.value(forKey: "interactiveContentPopGestureRecognizer") as? UIGestureRecognizer {
                contentPop.isEnabled = true
                contentPop.delegate = nav
            }
        }
    }
}

extension View {
    func enableSwipeBack() -> some View {
        modifier(SwipeBackModifier())
    }
}
