import SwiftData
import SwiftUI

/// Spotify-style Magazine Issue Playlist view:
/// Track completion across every piece in an issue, save to library, and download / pause / re-download /
/// delete offline copies using your authenticated Substack, Atlantic, NYT, or magazine sessions.
struct IssuePlaylistView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Bindable var issue: IssuePlaylist
    @ObservedObject private var downloader = OfflineDownloader.shared
    @ObservedObject private var flipsterImporter = FlipsterImportService.shared

    @State private var showingSignInSheet = false
    @State private var showingSFPLSheet = false

    private var isSFPLIssue: Bool {
        issue.issueKey.hasPrefix("sfpl-pdf-")
    }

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
                    if isSFPLIssue {
                        Button {
                            pullViaSFPL(forceRedownload: false)
                        } label: {
                            Label("Pull Latest Issue via SFPL", systemImage: "arrow.down.circle")
                        }
                        .disabled(flipsterImporter.isImporting)

                        Button {
                            pullViaSFPL(forceRedownload: true)
                        } label: {
                            Label("Re-pull This Issue via SFPL", systemImage: "arrow.clockwise.circle")
                        }
                        .disabled(flipsterImporter.isImporting)

                        if flipsterImporter.isImporting {
                            Button(role: .destructive) {
                                flipsterImporter.cancelPull()
                            } label: {
                                Label("Cancel SFPL Pull", systemImage: "xmark.circle")
                            }
                        }
                    } else {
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
                    }

                    Divider()
                    Button(role: .destructive) {
                        DefaultPublications.deleteIssue(issue, in: modelContext)
                        try? modelContext.save()
                        dismiss()
                    } label: {
                        Label("Remove Issue", systemImage: "trash")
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
        .sheet(isPresented: $showingSFPLSheet) {
            SFPLLibrarySheet(initialMode: .autoSync)
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                if let coverStr = issue.coverImageURL, !coverStr.isEmpty {
                    MontaigneCoverImage(urlString: coverStr) {
                        Color(hex: issue.accentHex).opacity(0.3)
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
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("\(issue.readCount) of \(issue.articles.count) read · \(issue.offlineCount) offline")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
            }

            ProgressView(value: issue.completionRatio)
                .tint(Color(hex: issue.accentHex))

            HStack(spacing: 10) {
                if isSFPLIssue {
                    Button {
                        if flipsterImporter.isImporting {
                            flipsterImporter.cancelPull()
                        } else {
                            pullViaSFPL(forceRedownload: false)
                        }
                    } label: {
                        Label(
                            flipsterImporter.isImporting ? "Cancel Pull" : "Check Latest",
                            systemImage: flipsterImporter.isImporting ? "xmark.circle.fill" : "arrow.clockwise.circle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(flipsterImporter.isImporting ? .red : Color(hex: issue.accentHex))
                } else {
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
                }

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

            if isSFPLIssue && (
                (flipsterImporter.isImporting && (flipsterImporter.activeMagazineName == nil || flipsterImporter.activeMagazineName == issue.publication?.name))
                || (!flipsterImporter.statusMessage.isEmpty && flipsterImporter.lastStatusMagazineName == issue.publication?.name)
            ) {
                HStack(spacing: 8) {
                    if flipsterImporter.isImporting {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                    Text(flipsterImporter.statusMessage.isEmpty ? "Checking SFPL Flipster…" : flipsterImporter.statusMessage)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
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
                        Text("·")
                    }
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

    private func pullViaSFPL(forceRedownload: Bool) {
        guard SFPLKeychainStore.hasCredentials else {
            showingSFPLSheet = true
            return
        }
        let magName = issue.publication?.name ?? issue.title
        flipsterImporter.startPull(magazineName: magName, forceRedownload: forceRedownload, in: modelContext)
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
