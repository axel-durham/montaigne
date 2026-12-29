import SwiftData
import SwiftUI

enum MontaigneTab: String, CaseIterable, Identifiable {
    case library = "Library"
    case quotes = "Quotes"
    case lists = "Lists"
    case explore = "Explore"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .library: return "book.fill"
        case .quotes: return "quote.opening"
        case .lists: return "list.bullet.rectangle.portrait.fill"
        case .explore: return "globe.americas.fill"
        }
    }
}

/// Shared UI chrome state so deep reader/detail views can cleanly hide the floating tab bar.
@MainActor
final class MontaigneChromeState: ObservableObject {
    static let shared = MontaigneChromeState()
    @Published var isTabBarHidden = false
}

struct RootTabView: View {
    @State private var selectedTab: MontaigneTab = .explore
    @State private var showingAddSource = false
    @ObservedObject private var chrome = MontaigneChromeState.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch selectedTab {
                case .library:
                    LibraryView()
                case .quotes:
                    QuotesBrowserView()
                case .lists:
                    ListsView()
                case .explore:
                    ExploreView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !chrome.isTabBarHidden {
                floatingTabBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: chrome.isTabBarHidden)
        .sheet(isPresented: $showingAddSource) {
            AddSourceSheet()
        }
    }

    // MARK: - Floating Liquid-Glass Tab Bar + Separate Circular "+" Button

    private var floatingTabBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(MontaigneTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                            selectedTab = tab
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundStyle(isSelected ? AppTheme.primaryInk : AppTheme.primaryInk.opacity(0.62))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.black.opacity(0.08))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.65), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.10), radius: 16, y: 6)

            Button {
                showingAddSource = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(AppTheme.primaryInk)
                    .frame(width: 56, height: 56)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.65), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add Link, Substack, or Magazine")
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }
}
