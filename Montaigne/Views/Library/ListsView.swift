import SwiftData
import SwiftUI

/// Lists tab: curated Magazine Issue Playlists (saved issues + recent magazine/Substack issues)
/// with Celine's fanned 3-cover artwork aesthetic.
struct ListsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \IssuePlaylist.publishedAt, order: .reverse) private var allIssues: [IssuePlaylist]
    @Query(sort: \Publication.sortOrder) private var publications: [Publication]

    @ObservedObject private var feedService = FeedService.shared
    @State private var showingSFPLHub = false

    private var savedIssues: [IssuePlaylist] {
        allIssues.filter(\.isSavedToLibrary)
    }

    private var recentIssues: [IssuePlaylist] {
        allIssues.filter { !$0.isSavedToLibrary && !$0.articles.isEmpty }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    headerRow

                    if !savedIssues.isEmpty {
                        issueSection(title: "Saved Issues", issues: savedIssues)
                    }

                    if !recentIssues.isEmpty {
                        issueSection(title: "Recent Issues", issues: recentIssues)
                    }

                    if savedIssues.isEmpty && recentIssues.isEmpty {
                        emptyListsView
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 108)
            }
            .background(AppTheme.paperBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                await feedService.refreshAll(publications: publications, in: modelContext)
            }
            .sheet(isPresented: $showingSFPLHub) {
                SFPLLibrarySheet()
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Text("Lists")
                .font(AppTheme.uiTitle(32, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            Spacer()

            HStack(spacing: 10) {
                GlassCircleButton(systemName: "building.columns", size: 38, iconSize: 15) {
                    showingSFPLHub = true
                }
                .accessibilityLabel("SF Public Library eMagazines")

                GlassCircleButton(systemName: "arrow.clockwise", size: 38, iconSize: 15) {
                    Task {
                        await feedService.refreshAll(publications: publications, in: modelContext)
                    }
                }
                .accessibilityLabel("Refresh Issues")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private func issueSection(title: String, issues: [IssuePlaylist]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(AppTheme.uiTitle(18, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)
                .padding(.horizontal, 20)

            LazyVStack(spacing: 14) {
                ForEach(issues) { issue in
                    NavigationLink {
                        IssuePlaylistView(issue: issue)
                    } label: {
                        issueListCard(issue)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            issue.isSavedToLibrary.toggle()
                            try? modelContext.save()
                        } label: {
                            Label(
                                issue.isSavedToLibrary ? "Unsave Issue" : "Save Issue",
                                systemImage: issue.isSavedToLibrary ? "bookmark.slash" : "bookmark"
                            )
                        }

                        Button(role: .destructive) {
                            DefaultPublications.deleteIssue(issue, in: modelContext)
                            try? modelContext.save()
                        } label: {
                            Label("Remove Issue", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func issueListCard(_ issue: IssuePlaylist) -> some View {
        HStack(spacing: 16) {
            FannedIssueCoverStack(issue: issue, size: 58)
                .frame(width: 64, height: 62)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(issue.publication?.name ?? issue.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                        .lineLimit(1)
                    Spacer()
                    if issue.isSavedToLibrary {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.primaryInk.opacity(0.6))
                    }
                }

                Text(issueDateLabel(issue))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryInk)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text("\(issue.articles.count) links")
                    if issue.readCount > 0 {
                        Text("· \(issue.readCount) read")
                    }
                    if issue.offlineCount > 0 {
                        Label("\(issue.offlineCount) offline", systemImage: "arrow.down.circle.fill")
                    }
                }
                .font(.caption)
                .foregroundStyle(AppTheme.tertiaryInk)
            }
        }
        .padding(14)
        .background(
            Color.luminousWash(hex: issue.accentHex, intensity: 0.14)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func issueDateLabel(_ issue: IssuePlaylist) -> String {
        let stripped = issue.title
            .replacingOccurrences(of: issue.publication?.name ?? "", with: "")
            .replacingOccurrences(of: "·", with: "")
            .replacingOccurrences(of: "(SFPL)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty && stripped.count <= 28 {
            return stripped
        }
        return DateFormatters.monthDay.string(from: issue.publishedAt)
    }

    private var emptyListsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 36))
                .foregroundStyle(AppTheme.tertiaryInk)
            Text("No issue playlists yet")
                .font(AppTheme.uiTitle(18, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)
            Text("Refresh your publications or pull an offline magazine issue via SFPL.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 72)
    }
}
