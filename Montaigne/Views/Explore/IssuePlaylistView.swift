import SwiftData
import SwiftUI

/// Spotify-style Magazine Issue Playlist view:
/// Track completion across every piece in an issue, save to library, and download / pause / re-download /
/// delete offline copies using your authenticated Substack, Atlantic, NYT, or magazine sessions.
struct IssuePlaylistView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var issue: IssuePlaylist
    @ObservedObject private var downloader = OfflineDownloader.shared

    @State private var showingSignInSheet = false

    var body: some View {
        List {
            Section {
                headerCard
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                ForEach(issue.sortedArticles) { article in
                    NavigationLink {
                        ArticleReaderView(article: article)
                    } label: {
                        articleRow(article)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            toggleRead(article)
                        } label: {
                            Label(article.isRead ? "Unread" : "Read", systemImage: article.isRead ? "circle" : "checkmark.circle.fill")
                        }
                        .tint(AppTheme.accentSage)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if article.isAvailableOffline {
                            Button(role: .destructive) {
                                downloader.deleteOfflineCache(for: article, in: modelContext)
                            } label: {
                                Label("Remove Offline", systemImage: "trash")
                            }
                        } else {
                            Button {
                                downloader.enqueue(articles: [article], in: modelContext)
                            } label: {
                                Label("Download", systemImage: "arrow.down.circle")
                            }
                            .tint(Color(hex: issue.accentHex))
                        }
                    }
                }
            } header: {
                Text("ARTICLES IN THIS ISSUE")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.paperBackground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    issue.isSavedToLibrary.toggle()
                    try? modelContext.save()
                } label: {
                    Image(systemName: issue.isSavedToLibrary ? "bookmark.fill" : "bookmark")
                }

                Menu {
                    Button {
                        downloader.enqueue(issue: issue, forceRedownload: false, in: modelContext)
                    } label: {
                        Label("Download Missing Offline", systemImage: "arrow.down.circle")
                    }

                    Button {
                        downloader.enqueue(issue: issue, forceRedownload: true, in: modelContext)
                    } label: {
                        Label("Re-download Full Issue", systemImage: "arrow.clockwise.circle")
                    }

                    if downloader.isDownloading {
                        Button {
                            downloader.pause()
                        } label: {
                            Label("Pause Downloads", systemImage: "pause.circle")
                        }
                    } else if downloader.isPaused {
                        Button {
                            downloader.resume()
                        } label: {
                            Label("Resume Downloads", systemImage: "play.circle")
                        }
                    }

                    if issue.offlineCount > 0 {
                        Divider()
                        Button(role: .destructive) {
                            downloader.deleteOfflineCache(for: issue, in: modelContext)
                        } label: {
                            Label("Delete Offline Copies", systemImage: "trash")
                        }
                    }

                    if issue.publication?.loginURL != nil {
                        Divider()
                        Button {
                            showingSignInSheet = true
                        } label: {
                            Label("Sign Into \(issue.publication?.name ?? "Publication")", systemImage: "key")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingSignInSheet) {
            if let loginStr = issue.publication?.loginURL, let url = URL(string: loginStr) {
                PublicationSignInSheet(
                    title: issue.publication?.name ?? "Sign In",
                    url: url
                )
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                if let coverStr = issue.coverImageURL, let url = URL(string: coverStr) {
                    AsyncImage(url: url) { phase in
                        if case .success(let img) = phase {
                            img.resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Color(hex: issue.accentHex).opacity(0.3)
                        }
                    }
                    .frame(width: 88, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text((issue.publication?.name ?? "Issue").uppercased())
                        .font(.caption.weight(.bold))
                        .tracking(1.0)
                        .foregroundStyle(Color(hex: issue.accentHex))

                    Text(issue.title)
                        .font(AppTheme.serifTitle(22, weight: .bold))
                        .foregroundStyle(AppTheme.primaryInk)

                    Text("\(issue.readCount) of \(issue.articles.count) read · \(issue.offlineCount) offline")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
            }

            ProgressView(value: issue.completionRatio)
                .tint(Color(hex: issue.accentHex))

            HStack(spacing: 10) {
                Button {
                    if downloader.isDownloading {
                        downloader.pause()
                    } else if downloader.isPaused {
                        downloader.resume()
                    } else {
                        downloader.enqueue(issue: issue, in: modelContext)
                    }
                } label: {
                    Label(
                        downloader.isDownloading ? "Pause Download" : (downloader.isPaused ? "Resume" : "Download Issue"),
                        systemImage: downloader.isDownloading ? "pause.fill" : "arrow.down.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: issue.accentHex))

                Button {
                    issue.isSavedToLibrary.toggle()
                    try? modelContext.save()
                } label: {
                    Label(
                        issue.isSavedToLibrary ? "Saved" : "Save",
                        systemImage: issue.isSavedToLibrary ? "bookmark.fill" : "bookmark"
                    )
                    .font(.subheadline.weight(.semibold))
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                }
                .buttonStyle(.bordered)
                .tint(Color(hex: issue.accentHex))
            }
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(hex: issue.accentHex).opacity(0.14), AppTheme.cardSurface],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .padding(.vertical, 6)
    }

    private func articleRow(_ article: Article) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                toggleRead(article)
            } label: {
                Image(systemName: article.isRead ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(article.isRead ? AppTheme.accentSage : AppTheme.secondaryInk.opacity(0.6))
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(article.title)
                    .font(AppTheme.serifTitle(16, weight: .medium))
                    .foregroundStyle(article.isRead ? AppTheme.secondaryInk : AppTheme.primaryInk)
                    .strikethrough(article.isRead, color: AppTheme.secondaryInk.opacity(0.6))

                HStack(spacing: 6) {
                    if !article.author.isEmpty {
                        Text(article.author)
                    }
                    Text("·")
                    Text("\(article.estimatedMinutes) min")
                    Spacer()
                    offlineBadge(for: article)
                }
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryInk)

                if let err = article.downloadErrorMessage, article.offlineState == .failed {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func offlineBadge(for article: Article) -> some View {
        switch article.offlineState {
        case .downloaded:
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(AppTheme.accentSage)
        case .downloading:
            ProgressView().scaleEffect(0.7)
        case .queued:
            Image(systemName: "clock")
                .foregroundStyle(AppTheme.secondaryInk)
        case .paused:
            Image(systemName: "pause.circle")
                .foregroundStyle(.orange)
        case .failed:
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .notDownloaded:
            EmptyView()
        }
    }

    private func toggleRead(_ article: Article) {
        article.isRead.toggle()
        article.readProgress = article.isRead ? 1.0 : 0.0
        if article.isRead {
            DiaryManager.recordArticleSaved(article, in: modelContext)
        }
        try? modelContext.save()
    }
}
