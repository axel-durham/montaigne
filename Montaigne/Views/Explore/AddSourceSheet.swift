import SwiftData
import SwiftUI

/// Add any Substack newsletter (free or paid), custom RSS magazine, or individual essay URL.
struct AddSourceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    enum AddMode: String, CaseIterable {
        case substack = "Substack"
        case article = "Save Link"
        case rss = "Magazine / RSS"
    }

    @State private var mode: AddMode = .substack
    @State private var inputText = ""
    @State private var customTitle = ""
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
                case .substack:
                    Section {
                        Button {
                            showingSubstackSync = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "envelope.open.fill")
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(Color(hex: "#D96A32"))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Sign in & Import All My Substacks")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    Text("Automatically pull every newsletter you subscribe to")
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
                        TextField("e.g. personalcanon or stratechery.com", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Display name (optional)", text: $customTitle)
                    } header: {
                        Text("Or Add a Single Substack")
                    } footer: {
                        Text("Enter a Substack handle, *.substack.com address, or custom domain.")
                    }

                case .article:
                    Section {
                        TextField("https://www.theatlantic.com/...", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Title (optional)", text: $customTitle)
                    } header: {
                        Text("Save Essay to Library & Diary")
                    } footer: {
                        Text("Montaigne will save the link, stamp today in your Reading Diary, and queue an offline copy using your signed-in sessions.")
                    }

                case .rss:
                    Section {
                        TextField("https://example.com/feed", text: $inputText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Publication name", text: $customTitle)
                    } header: {
                        Text("Custom Magazine or Blog Feed")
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
                errorMessage = "Enter a valid Substack name or URL."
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
                sortOrder: 50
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
            let pubName = host.replacingOccurrences(of: "www.", with: "")
            let title = customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? parsedURL.lastPathComponent.replacingOccurrences(of: "-", with: " ").capitalized
                : customTitle.trimmingCharacters(in: .whitespacesAndNewlines)

            let article = Article(
                url: rawURL,
                title: title.isEmpty ? pubName : title,
                publicationName: pubName,
                savedAt: Date(),
                isSaved: true
            )
            modelContext.insert(article)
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
