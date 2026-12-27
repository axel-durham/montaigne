import SwiftUI
import UIKit

enum AppTheme {
    static let paperBackground = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.08, green: 0.08, blue: 0.075, alpha: 1.0)
            : UIColor(red: 0.98, green: 0.97, blue: 0.95, alpha: 1.0)
    })

    static let cardSurface = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.13, green: 0.125, blue: 0.12, alpha: 1.0)
            : UIColor(red: 1.0, green: 0.996, blue: 0.988, alpha: 1.0)
    })

    static let subtleBorder = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.10)
            : UIColor(white: 0.0, alpha: 0.08)
    })

    static let primaryInk = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.95, green: 0.94, blue: 0.91, alpha: 1.0)
            : UIColor(red: 0.11, green: 0.10, blue: 0.09, alpha: 1.0)
    })

    static let secondaryInk = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.68, green: 0.66, blue: 0.62, alpha: 1.0)
            : UIColor(red: 0.42, green: 0.40, blue: 0.37, alpha: 1.0)
    })

    static let accentTerracotta = Color(red: 0.72, green: 0.32, blue: 0.22)
    static let accentSage = Color(red: 0.31, green: 0.48, blue: 0.40)

    static func serifTitle(_ size: CGFloat = 26, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func serifBody(_ size: CGFloat = 17) -> Font {
        .system(size: size, weight: .regular, design: .serif)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        case 8:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (180, 156, 132)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: 1.0
        )
    }
}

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
        f.dateStyle = .full
        f.timeStyle = .none
        return f
    }()

    static let monthYear: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    static let shortDate: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()
}

/// Resolves locally cached cover images (e.g. SFPL Flipster PDF covers in `Documents/Covers/`)
/// reliably even if iOS rotates the app's sandbox container UUID across Xcode rebuilds or app updates.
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

        // Bare filename fallback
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

/// Renders both local `file://` covers (synchronously via `UIImage`, surviving container UUID changes)
/// and remote `https://` covers (via `AsyncImage`).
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
