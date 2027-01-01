import SwiftData
import SwiftUI
import UIKit

/// Add any Link (magazine article, Substack post, or essay), Substack newsletter/writer,
/// or custom RSS magazine feed.
struct AddSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var readingLists: [ReadingList]

    enum AddMode: String, CaseIterable {
        case article = "Save Link"
        case substack = "Substack"
        case rss = "Magazine"
    }

    @State private var mode: AddMode = .article
    @State private var inputText = ""
    @State private var customTitle = ""
    @State private var linkNote = ""
    @State private var selectedListID: UUID?
    @State private var clipboardURL: String?
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var showingSubstackSync = false

    var body: some View {
        NavigationStack {
            Form {
                Picker("Type", selection: $mode) {
                    ForEach(AddMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

                switch mode {
                case .article:
                    if let copied = clipboardURL, inputText.isEmpty {
                        Section {
                            Button {
                                inputText = copied
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.on.clipboard")
                                        .foregroundStyle(AppTheme.primaryInk)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Paste copied link")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(AppTheme.primaryInk)
                                        Text(copied)
                                            .font(.caption)
                                            .foregroundStyle(AppTheme.secondaryInk)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }

                    Section {
                        TextField("https://www.theatlantic.com/…", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Title (optional — auto-fetched)", text: $customTitle)
                        TextField("Note (optional)", text: $linkNote, axis: .vertical)
                            .lineLimit(2...4)
                    } header: {
                        Text("Save Link")
                    } footer: {
                        Text("Works for magazine articles, Substack posts, and web essays. Montaigne fetches metadata, stamps today in your Reading Diary, and queues an offline copy.")
                    }

                    if !readingLists.isEmpty {
                        Section("Add to List") {
                            Picker("List", selection: $selectedListID) {
                                Text("Library only").tag(UUID?.none)
                                ForEach(ReadingListManager.sortedForPicker(readingLists)) { list in
                                    Text(list.title).tag(Optional(list.id))
                                }
                            }
                        }
                    }

                case .substack:
                    Section {
                        Button {
                            showingSubstackSync = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "envelope.open.fill")
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(Color(hex: "#FF6719"))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Sign in & Sync Substacks & Writers")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    Text("Pulls subscribed publications, individual @writers & inbox posts")
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section {
                        TextField("e.g. personalcanon, @handle, or substack.com/@handle", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Display name (optional)", text: $customTitle)
                    } header: {
                        Text("Or Add a Single Substack / Writer")
                    } footer: {
                        Text("Enter a Substack handle, @writer profile, *.substack.com address, or custom domain.")
                    }

                case .rss:
                    Section {
                        TextField("https://example.com/feed", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Publication name", text: $customTitle)
                    } header: {
                        Text("Custom Magazine or RSS Feed")
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("Add to Montaigne")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let str = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   (str.hasPrefix("https://") || str.hasPrefix("http://")),
                   URL(string: str) != nil {
                    clipboardURL = str
                }
            }
            .sheet(isPresented: $showingSubstackSync) {
                SubstackSyncSheet()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if isWorking {
                            ProgressView()
                        } else {
                            Text("Add")
                        }
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)
                }
            }
        }
    }

    private func submit() async {
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        switch mode {
        case .substack:
            guard let normalized = FeedService.normalizeSubstackInput(inputText) else {
                errorMessage = "Enter a valid Substack handle, @profile, or URL."
                return
            }
            let name = customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? normalized.name
                : customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let pub = Publication(
                name: name,
                shortName: String(name.prefix(11)),
                category: .substack,
                feedURL: normalized.feedURL,
                homeURL: normalized.homeURL,
                loginURL: "https://substack.com/sign-in",
                accentHex: "#D96A32",
                iconSystemName: "envelope.open.fill",
                requiresSubscription: true,
                sortOrder: 50,
                substackHandle: normalized.handle
            )
            modelContext.insert(pub)
            try? modelContext.save()
            await FeedService.shared.refresh(publication: pub, in: modelContext)
            dismiss()

        case .article:
            var rawURL = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawURL.hasPrefix("http://") && !rawURL.hasPrefix("https://") {
                rawURL = "https://" + rawURL
            }
            guard let parsedURL = URL(string: rawURL), let host = parsedURL.host else {
                errorMessage = "Please enter a valid web link."
                return
            }

            let meta = await FeedService.fetchLinkMetadata(for: rawURL)
            let fallbackHost = host.replacingOccurrences(of: "www.", with: "")
            let pubName = (meta?.siteName?.isEmpty == false) ? meta!.siteName! : fallbackHost
            let cleanCustomTitle = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackTitle = parsedURL.lastPathComponent
                .replacingOccurrences(of: "-", with: " ")
                .capitalized
            let finalTitle = !cleanCustomTitle.isEmpty
                ? cleanCustomTitle
                : ((meta?.title?.isEmpty == false) ? meta!.title! : (fallbackTitle.isEmpty ? fallbackHost : fallbackTitle))
            let cleanNote = linkNote.trimmingCharacters(in: .whitespacesAndNewlines)

            var primaryHex = "#6B7C93"
            var secondaryHex = "#C9D3E0"
            if let img = meta?.imageURL, !img.isEmpty {
                let palette = await ColorExtractor.shared.palette(forImageURL: img, fallbackHex: primaryHex)
                primaryHex = palette.primaryHex
                secondaryHex = palette.secondaryHex
            }

            let article = Article(
                url: rawURL,
                title: finalTitle,
                author: meta?.author ?? "",
                publicationName: pubName,
                excerpt: meta?.excerpt ?? "",
                coverImageURL: meta?.imageURL,
                keyColorHex: primaryHex,
                secondaryColorHex: secondaryHex,
                publishedAt: Date(),
                savedAt: Date(),
                isSaved: true,
                userNote: cleanNote.isEmpty ? nil : cleanNote
            )
            modelContext.insert(article)
            if let listID = selectedListID,
               let targetList = readingLists.first(where: { $0.id == listID }) {
                targetList.add(article.id)
            }
            DiaryManager.recordArticleSaved(article, in: modelContext)
            OfflineDownloader.shared.enqueue(articles: [article], in: modelContext)
            try? modelContext.save()
            dismiss()

        case .rss:
            var feedURL = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !feedURL.hasPrefix("http://") && !feedURL.hasPrefix("https://") {
                feedURL = "https://" + feedURL
            }
            guard let url = URL(string: feedURL), let host = url.host else {
                errorMessage = "Please enter a valid RSS feed URL."
                return
            }
            let name = customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? host.replacingOccurrences(of: "www.", with: "")
                : customTitle.trimmingCharacters(in: .whitespacesAndNewlines)

            let pub = Publication(
                name: name,
                shortName: String(name.prefix(11)),
                category: .magazine,
                feedURL: feedURL,
                homeURL: "https://\(host)",
                accentHex: "#556B5E",
                iconSystemName: "doc.richtext",
                sortOrder: 60
            )
            modelContext.insert(pub)
            try? modelContext.save()
            await FeedService.shared.refresh(publication: pub, in: modelContext)
            dismiss()
        }
    }
}
