import SwiftData
import SwiftUI

struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \IssuePlaylist.publishedAt, order: .reverse) private var allIssues: [IssuePlaylist]
    @Query(sort: \Article.savedAt, order: .reverse) private var allArticles: [Article]

    enum LibraryFilter: String, CaseIterable {
        case saved = "Saved"
        case offline = "Offline"
        case finished = "Finished"
    }

    @State private var filter: LibraryFilter = .saved
    @State private var showingAccountsHub = false
    @State private var showingAddSource = false
    @State private var showingSFPLHub = false

    private var savedIssues: [IssuePlaylist] {
        allIssues.filter(\.isSavedToLibrary)
    }

    private var filteredArticles: [Article] {
        switch filter {
        case .saved:
            return allArticles.filter { $0.isSaved || $0.isInProgress }
        case .offline:
            return allArticles.filter(\.isAvailableOffline)
        case .finished:
            return allArticles.filter(\.isRead)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingAccountsHub = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "link.circle.fill")
                                .font(.title2)
                                .foregroundStyle(AppTheme.accentTerracotta)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Subscriptions & Book Syncs")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Substack, Kindle & Magazines")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }

                    Button {
                        showingSFPLHub = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "building.columns.fill")
                                .font(.title3)
                                .foregroundStyle(Color(hex: "#2C5E7A"))
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("SF Public Library")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Pull & browse eMagazines via Flipster")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !savedIssues.isEmpty {
                    Section("Saved Issue Playlists") {
                        ForEach(savedIssues) { issue in
                            NavigationLink {
                                IssuePlaylistView(issue: issue)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(issue.title)
                                        .font(AppTheme.serifTitle(16, weight: .semibold))
                                    Text("\(issue.readCount)/\(issue.articles.count) read · \(issue.offlineCount) offline")
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    DefaultPublications.deleteIssue(issue, in: modelContext)
                                    try? modelContext.save()
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                Section {
                    Picker("Filter", selection: $filter) {
                        ForEach(LibraryFilter.allCases, id: \.self) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                    if filteredArticles.isEmpty {
                        Text("No pieces in \(filter.rawValue.lowercased()) yet.")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(filteredArticles) { article in
                            NavigationLink {
                                ArticleReaderView(article: article)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(article.publicationName.uppercased())
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(Color(hex: article.keyColorHex))
                                    Text(article.title)
                                        .font(AppTheme.serifTitle(16, weight: .medium))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    HStack(spacing: 8) {
                                        if !article.author.isEmpty {
                                            Text(article.author)
                                        }
                                        if article.isAvailableOffline {
                                            Label("Offline", systemImage: "arrow.down.circle.fill")
                                                .foregroundStyle(AppTheme.accentSage)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                } header: {
                    Text("Pieces")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AppTheme.paperBackground)
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAddSource = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
            .sheet(isPresented: $showingSFPLHub) {
                SFPLLibrarySheet()
            }
            .sheet(isPresented: $showingAddSource) {
                AddSourceSheet()
            }
        }
    }
}
