import Foundation
import UIKit

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, *)
@Generable
struct DropCapRepairOutput {
    @Guide(description: "The restored complete first word of the sentence (including the missing capitalized initial letter).")
    var restoredFirstWord: String
}

@available(iOS 26.0, *)
@Generable
struct SandwichedBlockClassification {
    @Guide(description: "True if the middle text is an unrelated photo caption, pull-quote, magazine header/footer, or advertisement interrupting the sentence; false if it is part of the article body prose.")
    var isInterruptionNotBody: Bool
}

@available(iOS 26.0, *)
@Generable
struct GarbledParagraphRepairOutput {
    @Guide(description: "The exact paragraph with ONLY broken PDF spacing, missing drop-cap letters, or stuttered duplicate tokens repaired. Never paraphrase, summarize, or change wording.")
    var repairedText: String
}
#endif

/// Two-tier PDF text polish engine:
/// - **Tier 1 (Deterministic, Offline, Sub-Millisecond)**:
///   Repairs PDFKit kerning & ligature splits (`Th e` -> `The`, `diff erent` -> `different`,
///   `unidentifi able` -> `unidentifiable`, `cour t` -> `court`), dropped `/ToUnicode` ligatures
///   (`traf cking` -> `trafficking`), Unicode soft/non-breaking hyphens (`Sicil‑ ian` -> `Sicilian`),
///   possessive apostrophe gaps (`Leopard ’s` -> `Leopard’s`), tracked ALL-CAPS splits, and overprint
///   stutter words, validated strictly against iOS's on-device `UITextChecker` lexicon.
/// - **Tier 2 (Surgical On-Device `FoundationModels` Pass, iOS 26+)**:
///   Invoked ONLY on individual Tier-1-flagged anomalies (decapitated graphic drop caps like
///   `"n January 3, 2025..."`, ambiguous short blocks interrupting a sentence, or paragraphs still
///   containing multiple dictionary misses), using `guardrails: .permissiveContentTransformations`
///   with a strict word-preservation guard and silent fallback to Tier 1 on refusal or unavailability.
@MainActor
final class PDFTextPolishService {
    static let shared = PDFTextPolishService()

    private let checker = UITextChecker()
    private var lexiconCache: [String: Bool] = [:]

    /// Valid standalone English words ending in `ff`/`fi`/`fl` that must NEVER be merged with the next word.
    private let validFFWords: Set<String> = [
        "off", "staff", "stiff", "cliff", "buff", "kabuff", "gaff", "snuff", "sheriff",
        "scoff", "standoff", "nuff", "fi", "sci-fi", "wi-fi", "hi-fi", "lo-fi",
        "cuff", "bluff", "puff", "fluff", "riff", "tariff", "stuff", "gruff", "muff",
        "scruff", "whiff", "skiff", "spiff", "biff", "jiff", "tiff", "toff", "doff",
        "chaff", "quaff", "riffraff", "handoff", "kickoff", "layoff", "payoff",
        "playoff", "runoff", "spinoff", "takeoff", "tradeoff", "cutoff", "dropoff",
        "ripoff", "sendoff", "showoff", "shutoff", "tipoff", "turnoff", "writeoff",
        "bailiff", "mastiff", "plaintiff", "pontiff", "midriff", "dandruff", "handcuff",
        "earmuff", "woodruff", "chafe", "puff", "muff"
    ]

    /// Compound prefixes that legitimately retain their hyphen when wrapped across PDF lines.
    private let keepHyphenPrefixes: Set<String> = [
        "self", "non", "anti", "co", "ex", "mid", "all", "well", "high", "low",
        "full", "half", "long", "short", "white", "black", "blue", "red", "camo",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "cross", "bog", "lower", "upper", "twelve", "eight", "ten", "dorm", "mint",
        "graphic", "middle", "vice", "sub", "pre", "post", "pro", "quasi", "pseudo",
        "semi", "multi", "ultra", "pan", "neo", "re", "two", "three", "four", "five",
        "six", "seven", "nine", "eleven", "one", "old", "new", "right", "left"
    ]

    /// Function/common stutter words that are always accidental PDF overprints when duplicated consecutively.
    private let stutterWords: Set<String> = [
        "the", "to", "in", "of", "and", "a", "an", "is", "are", "was", "were",
        "while", "with", "for", "from", "by", "at", "on", "or", "but", "not",
        "this", "that", "these", "those", "hear", "lift", "bathtub", "pe", "mands"
    ]

    private init() {}

    // MARK: - Lexicon Lookup (Memoized UITextChecker)

    func isValidEnglishWord(_ raw: String) -> Bool {
        let word = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard !word.isEmpty else { return false }
        let lower = word.lowercased()
        if lower == "a" || lower == "i" { return true }
        if lower.count == 1 { return false }
        if let cached = lexiconCache[lower] { return cached }

        let ns = word as NSString
        let range = NSRange(location: 0, length: ns.length)
        let misspelled = checker.rangeOfMisspelledWord(
            in: word,
            range: range,
            startingAt: 0,
            wrap: false,
            language: "en_US"
        )
        var ok = misspelled.location == NSNotFound
        if !ok && word != lower {
            let lns = lower as NSString
            let lmiss = checker.rangeOfMisspelledWord(
                in: lower,
                range: NSRange(location: 0, length: lns.length),
                startingAt: 0,
                wrap: false,
                language: "en_US"
            )
            ok = lmiss.location == NSNotFound
        }
        if lexiconCache.count > 12_000 {
            lexiconCache.removeAll(keepingCapacity: true)
        }
        lexiconCache[lower] = ok
        return ok
    }

    // MARK: - Full Polish Pipeline (Tier 1 + Surgical Tier 2)

    func polishArticleParagraphs(_ rawParagraphs: [String], enableFoundationModelPass: Bool = true) async -> [String] {
        // Tier 1: Deterministic typography, ligature, de-kerning, and stutter cleanup
        var cleaned: [String] = []
        cleaned.reserveCapacity(rawParagraphs.count)

        for para in rawParagraphs {
            if PDFInlineFigureMarker.isFigureBlock(para) {
                cleaned.append(para)
                continue
            }
            let fixed = polishSingleParagraphDeterministic(para)
            if !fixed.isEmpty {
                cleaned.append(fixed)
            }
        }

        // Re-attach standalone 1-letter uppercase drop caps separated by a deck/byline/figure from their decapitated paragraph
        cleaned = reattachNearbySplitDropCaps(cleaned)

        // Remove duplicate pull-quotes whose body sentence already exists in a longer paragraph of the same article
        cleaned = stripDuplicatePullQuotes(cleaned)

        // Tier 2: Surgical on-device FoundationModels pass ONLY on flagged anomalies
        if enableFoundationModelPass {
            cleaned = await polishFlaggedAnomaliesWithFoundationModels(cleaned)
        }

        return cleaned
    }

    // MARK: - Tier 1: Deterministic Repair

    func polishSingleParagraphDeterministic(_ input: String) -> String {
        var text = input
            .replacingOccurrences(of: "\u{00AD}", with: "")       // invisible soft hyphen
            .replacingOccurrences(of: "\u{FFFC}", with: "")       // inline object replacement ￼
            .replacingOccurrences(of: "\u{200B}", with: "")       // zero-width space
            .replacingOccurrences(of: "\u{FEFF}", with: "")       // BOM
            .replacingOccurrences(of: "\u{00A0}", with: " ")      // NBSP

        // 1. Rejoin Unicode/ASCII hyphenated line-wrap splits ("Sicil‑ ian" -> "Sicilian", "anti- Sharia" -> "anti-Sharia")
        text = repairHyphenatedSplits(text)

        // 1b. Fix doubled opening drop cap glued with space ("OO ne Friday night" -> "One Friday night")
        text = text.replacingOccurrences(
            of: #"^([A-Z])\1\s+([a-z]{2,})"#,
            with: "$1$2",
            options: .regularExpression
        )

        // 1c. Collapse repeated tail phrase glued without space ("...an epidemic of murders.an epidemic of murders." -> "...an epidemic of murders.")
        text = collapseRepeatedTailPhrase(text)

        // 2. Collapse spurious spaces before apostrophe contractions/possessives ("Leopard ’s" -> "Leopard’s")
        text = text.replacingOccurrences(
            of: #"([A-Za-z]{2,})\s+([’'](?:s|t|re|ll|ve|d|m))\b"#,
            with: "$1$2",
            options: .regularExpression
        )

        // 3. Fix glued doubled tokens from PDF overprints ("liftlift" -> "lift", "bathtubbathtub" -> "bathtub", "THOMPSONTHOMPSON" -> "THOMPSON")
        text = collapseGluedTokenStutters(text)

        // 4. Repair tracked ALL-CAPS kerning splits ("NIGHTS OU T OF BA LT IMOR E , THE STOR M HIT")
        text = repairTrackedAllCapsSplits(text)

        // 5. Dictionary-backed de-kerning & dropped-ligature recovery ("Th e", "diff erent", "cour t", "traf cking")
        text = repairKerningAndLigatureSplits(text)

        // 6. Collapse accidental adjacent stutter words ("the the the" -> "the", "hear hear" -> "hear")
        text = collapseConsecutiveStutterWords(text)

        // 7. Normalize spacing around punctuation
        text = text
            .replacingOccurrences(of: #"\s+([,.;:?!])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return text
    }

    private func repairHyphenatedSplits(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"([A-Za-z]{2,})[\x{2010}\x{2011}-]\s+([A-Za-z]{2,})"#) else {
            return input
        }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        var result = input
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let leftRange = Range(match.range(at: 1), in: result),
                  let rightRange = Range(match.range(at: 2), in: result) else { continue }
            let left = String(result[leftRange])
            let right = String(result[rightRange])
            let rightStartsUpper = right.first?.isUppercase == true
            let joined = left + right
            let keepHyphen = keepHyphenPrefixes.contains(left.lowercased())
            if rightStartsUpper {
                // Only close space before capitalized right side when left is a compound prefix ("anti- Sharia" -> "anti-Sharia")
                if keepHyphen {
                    result.replaceSubrange(fullRange, with: "\(left)-\(right)")
                }
            } else if keepHyphen && !isValidEnglishWord(joined) {
                result.replaceSubrange(fullRange, with: "\(left)-\(right)")
            } else if isValidEnglishWord(joined) || !isValidEnglishWord(left) {
                result.replaceSubrange(fullRange, with: joined)
            } else {
                result.replaceSubrange(fullRange, with: "\(left)-\(right)")
            }
        }
        return result
    }

    private func collapseRepeatedTailPhrase(_ input: String) -> String {
        // Handles PDF overprints where the trailing phrase of a line is repeated twice without space
        // (e.g. "...is driving an epidemic of murders.an epidemic of murders.")
        guard let regex = try? NSRegularExpression(pattern: #"(.{10,80}?)\1$"#) else { return input }
        let ns = input as NSString
        guard let match = regex.firstMatch(in: input, range: NSRange(location: 0, length: ns.length)),
              let fullRange = Range(match.range, in: input),
              let onceRange = Range(match.range(at: 1), in: input) else {
            return input
        }
        var out = input
        out.replaceSubrange(fullRange, with: String(input[onceRange]))
        return out
    }

    private func collapseGluedTokenStutters(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Za-z]{3,14})\1\b"#) else {
            return input
        }
        let validDoubles: Set<String> = [
            "bonbon", "cancan", "chacha", "choochoo", "couscous", "beriberi",
            "agaragar", "murmur", "tartar", "dumdum", "froufrou", "pompom",
            "tantan", "tomtom", "manman", "booboo"
        ]
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        var result = input
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let halfRange = Range(match.range(at: 1), in: result) else { continue }
            let full = String(result[fullRange])
            if validDoubles.contains(full.lowercased()) { continue }
            let half = String(result[halfRange])
            if !isValidEnglishWord(full) {
                result.replaceSubrange(fullRange, with: half)
            }
        }
        return result
    }

    private func repairTrackedAllCapsSplits(_ input: String) -> String {
        // Only run when a paragraph is mostly ALL CAPS or contains multiple adjacent 1-4 letter uppercase fragments
        let tokens = input.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 4 else { return input }
        let shortUpperCount = tokens.filter { t in
            let core = t.trimmingCharacters(in: .punctuationCharacters)
            return !core.isEmpty && core.count <= 4 && core == core.uppercased() && core.allSatisfy(\.isLetter)
        }.count
        guard shortUpperCount >= 3 else { return input }

        var out: [String] = []
        var i = 0
        while i < tokens.count {
            let cur = tokens[i]
            let curCore = cur.trimmingCharacters(in: .punctuationCharacters)
            let isShortUpper = !curCore.isEmpty && curCore.count <= 5 && curCore == curCore.uppercased() && curCore.allSatisfy(\.isLetter)
            if isShortUpper && i + 1 < tokens.count {
                // Try merging 2, 3, or 4 adjacent uppercase fragments if they form a valid English word
                var merged = false
                for span in stride(from: min(4, tokens.count - i), through: 2, by: -1) {
                    let slice = tokens[i..<(i + span)]
                    // Only the last token in the span may carry trailing punctuation
                    let allUpperFrag = slice.enumerated().allSatisfy { idx, tok in
                        let clean = (idx == span - 1) ? tok.trimmingCharacters(in: .punctuationCharacters) : tok
                        return !clean.isEmpty && clean == clean.uppercased() && clean.allSatisfy(\.isLetter)
                    }
                    guard allUpperFrag else { continue }
                    let lastTok = slice.last!
                    let trailingPunct = String(lastTok.reversed().prefix(while: { $0.isPunctuation }).reversed())
                    let combinedCore = slice.map { $0.trimmingCharacters(in: .punctuationCharacters) }.joined()
                    // Require at least one piece to NOT be a valid short word like "OF", "IN", "TO", "THE", "A", "I"
                    let allStandaloneValid = slice.allSatisfy { tok in
                        let c = tok.trimmingCharacters(in: .punctuationCharacters).lowercased()
                        return ["a", "i", "in", "of", "to", "on", "at", "by", "as", "is", "it", "or", "an", "no", "so", "we", "he", "be", "do", "go", "up", "the", "and", "for", "but", "not", "hit", "out", "day", "man", "new", "old", "one", "two", "all", "had", "has", "was", "are", "you", "his", "her", "its", "our", "she", "who", "why", "how", "can", "may", "did", "see", "saw", "now", "way"].contains(c)
                    }
                    if !allStandaloneValid && isValidEnglishWord(combinedCore.lowercased()) {
                        out.append(combinedCore + trailingPunct)
                        i += span
                        merged = true
                        break
                    }
                }
                if merged { continue }
            }
            out.append(cur)
            i += 1
        }
        return out.joined(separator: " ")
    }

    private func repairKerningAndLigatureSplits(_ input: String) -> String {
        let tokens = input.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 2 else { return input }

        var out: [String] = []
        var i = 0

        while i < tokens.count {
            if i + 1 < tokens.count {
                let leftRaw = tokens[i]
                let rightRaw = tokens[i + 1]

                // Split leading punctuation on left and trailing punctuation on right
                let leadingPunct = String(leftRaw.prefix(while: { $0.isPunctuation }))
                let leftCore = String(leftRaw.dropFirst(leadingPunct.count))
                let trailingPunct = String(rightRaw.reversed().prefix(while: { $0.isPunctuation }).reversed())
                let rightCore = String(rightRaw.dropLast(trailingPunct.count))

                let leftHasMidPunct = leftCore.contains(where: { $0.isPunctuation && $0 != "-" && $0 != "’" && $0 != "'" })
                let rightIsLowerLetters = !rightCore.isEmpty && rightCore.allSatisfy { $0.isLowercase || $0 == "-" || $0 == "’" || $0 == "'" }

                if !leftCore.isEmpty && !leftHasMidPunct && rightIsLowerLetters {
                    let leftLower = leftCore.lowercased()
                    let joined = leftCore + rightCore

                    // Case A: Known `Th`/`Wh`/`Sh` ligature split ("Th e" -> "The", "Th is" -> "This", "Th ere" -> "There")
                    if ["th", "wh", "sh"].contains(leftLower), isValidEnglishWord(joined) {
                        out.append(leadingPunct + joined + trailingPunct)
                        i += 2
                        continue
                    }

                    // Case B: `fi`/`fl`/`ff`/`ffi`/`ffl` ligature split ("diff erent", "fl oor", "fi rst", "unidentifi able", "eff ective", "fl ashlight", "fulfi ll")
                    let endsInLig = leftLower.hasSuffix("fi") || leftLower.hasSuffix("fl") || leftLower.hasSuffix("ff")
                    let isBareLigPrefix = ["fi", "fl", "ff"].contains(leftLower)
                    if endsInLig
                        && !validFFWords.contains(leftLower)
                        && (!isValidEnglishWord(leftCore) || !isValidEnglishWord(rightCore) || isBareLigPrefix)
                        && isValidEnglishWord(joined) {
                        out.append(leadingPunct + joined + trailingPunct)
                        i += 2
                        continue
                    }

                    // Case C: General intra-word kerning split ("cour t-mandated" -> "court-mandated", "un commonly" -> "uncommonly")
                    let leftValid = isValidEnglishWord(leftCore)
                    let rightValid = isValidEnglishWord(rightCore)
                    if (!leftValid || (!rightValid && rightCore.count <= 4))
                        && leftCore.count >= 2 && leftCore.allSatisfy(\.isLetter)
                        && isValidEnglishWord(joined) {
                        // Guard against accidentally joining two real words where left was just a proper noun
                        let isCapitalizedProper = leftCore.first?.isUppercase == true && leftCore.count >= 4 && rightValid
                        if !isCapitalizedProper {
                            out.append(leadingPunct + joined + trailingPunct)
                            i += 2
                            continue
                        }
                    }

                    // Case D: Dropped `/ToUnicode` ligature turned into space ("traf cking" -> "trafficking")
                    if !leftValid && !rightValid && leftCore.count >= 2 && rightCore.count >= 2
                        && leftCore.allSatisfy(\.isLetter) && rightCore.allSatisfy(\.isLetter) {
                        let ligatures = ["fi", "fl", "ff", "ffi", "ffl"]
                        let validCandidates = ligatures
                            .map { leftCore + $0 + rightCore }
                            .filter { isValidEnglishWord($0) }
                        if validCandidates.count == 1 {
                            out.append(leadingPunct + validCandidates[0] + trailingPunct)
                            i += 2
                            continue
                        }
                    }
                }
            }

            out.append(tokens[i])
            i += 1
        }

        return out.joined(separator: " ")
    }

    private func collapseConsecutiveStutterWords(_ input: String) -> String {
        let tokens = input.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 2 else { return input }

        var out: [String] = []
        var i = 0
        while i < tokens.count {
            let cur = tokens[i]
            let curClean = cur.trimmingCharacters(in: .punctuationCharacters).lowercased()

            // Collapse 3+ identical consecutive words unconditionally (never valid English prose)
            var runEnd = i + 1
            while runEnd < tokens.count,
                  tokens[runEnd].trimmingCharacters(in: .punctuationCharacters).lowercased() == curClean {
                runEnd += 1
            }
            let runLen = runEnd - i
            if runLen >= 3 && !curClean.isEmpty {
                out.append(tokens[runEnd - 1])
                i = runEnd
                continue
            }

            // Collapse 2x stutter on known PDF overprint function words or exact punctuated duplicates ("mands. mands.")
            if runLen == 2 && !curClean.isEmpty {
                let isKnownStutter = stutterWords.contains(curClean)
                let isExactPunctuatedNonWord = (cur == tokens[i + 1]) && !isValidEnglishWord(curClean) && curClean.count >= 2
                let isSingleLetterRepeat = curClean.count == 1 && curClean != "a" && curClean != "i"
                if isKnownStutter || isExactPunctuatedNonWord || isSingleLetterRepeat {
                    out.append(tokens[i + 1])
                    i += 2
                    continue
                }
            }

            out.append(cur)
            i += 1
        }
        return out.joined(separator: " ")
    }

    // MARK: - Deterministic Drop-Cap & Pull-Quote Cleanup

    /// Re-attaches a standalone 1-letter uppercase drop-cap paragraph (e.g. "O") to a nearby
    /// decapitated lowercase paragraph ("n January 3, 2025...") even if a deck, byline, or figure sits between them.
    private func reattachNearbySplitDropCaps(_ paragraphs: [String]) -> [String] {
        var result = paragraphs
        var removeIndices: Set<Int> = []
        for i in result.indices {
            let p = result[i].trimmingCharacters(in: .whitespacesAndNewlines)
            guard p.count == 1, let ch = p.first, ch.isUppercase else { continue }
            // Look ahead up to 3 blocks for a lowercase-starting paragraph where prepending `ch` creates a valid word
            for j in (i + 1)..<min(result.count, i + 4) {
                let target = result[j]
                guard !PDFInlineFigureMarker.isFigureBlock(target),
                      let first = target.first, first.isLowercase else { continue }
                let firstWord = String(target.prefix(while: { $0.isLetter }))
                let candidate = String(ch) + firstWord
                if isValidEnglishWord(candidate) && (!isValidEnglishWord(firstWord) || firstWord.count == 1) {
                    result[j] = String(ch) + target
                    removeIndices.insert(i)
                    break
                }
            }
        }
        if removeIndices.isEmpty { return result }
        return result.enumerated().compactMap { removeIndices.contains($0.offset) ? nil : $0.element }
    }

    /// Removes callout pull-quote paragraphs whose core sentence duplicates body prose elsewhere
    /// in the same article, and stitches any sentence the pull-quote had split in half.
    private func stripDuplicatePullQuotes(_ paragraphs: [String]) -> [String] {
        func normalizedWords(_ s: String) -> String {
            s.lowercased()
                .replacingOccurrences(of: #"[^a-z0-9\s]"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let norms = paragraphs.map { PDFInlineFigureMarker.isFigureBlock($0) ? "" : normalizedWords($0) }
        let compactNoSpaces = norms.map { $0.replacingOccurrences(of: " ", with: "") }
        var indicesToRemove: Set<Int> = []

        // Pass 1: Detect multi-paragraph tracked ALL-CAPS pull-quote clusters
        // (e.g. "THE IDEA THAT IS LAM" / "ANY W HERE..." / "SUB UR B TO SUB UR B." sandwiched mid-sentence)
        func isShortAllCapsLine(_ s: String) -> Bool {
            guard !PDFInlineFigureMarker.isFigureBlock(s), s.count >= 3, s.count <= 64 else { return false }
            let hasLetters = s.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            return hasLetters && s == s.uppercased() && !s.hasPrefix("BY ")
        }
        var runStart = 0
        while runStart < paragraphs.count {
            if isShortAllCapsLine(paragraphs[runStart]) {
                var runEnd = runStart + 1
                while runEnd < paragraphs.count && isShortAllCapsLine(paragraphs[runEnd]) {
                    runEnd += 1
                }
                let runLen = runEnd - runStart
                if runLen >= 2 {
                    let prevEndsMidSentence: Bool = {
                        guard runStart > 0 else { return false }
                        let prev = paragraphs[runStart - 1].trimmingCharacters(in: .whitespaces)
                        guard !PDFInlineFigureMarker.isFigureBlock(prev), let last = prev.last else { return false }
                        return ![".", "?", "!", "”", "\"", "’", "♦", ":"].contains(last)
                    }()
                    let nextStartsLower: Bool = {
                        guard runEnd < paragraphs.count else { return false }
                        let next = paragraphs[runEnd].trimmingCharacters(in: .whitespaces)
                        guard !PDFInlineFigureMarker.isFigureBlock(next), let first = next.first else { return false }
                        return first.isLowercase
                    }()
                    let combinedCompact = compactNoSpaces[runStart..<runEnd].joined()
                    let matchesBodyElsewhere: Bool = {
                        guard combinedCompact.count >= 24 else { return false }
                        let probe = String(combinedCompact.dropFirst(min(4, combinedCompact.count / 6)).prefix(28))
                        return compactNoSpaces.indices.contains { j in
                            (j < runStart || j >= runEnd)
                                && compactNoSpaces[j].count > combinedCompact.count
                                && compactNoSpaces[j].contains(probe)
                        }
                    }()
                    if (prevEndsMidSentence && nextStartsLower) || matchesBodyElsewhere {
                        for k in runStart..<runEnd { indicesToRemove.insert(k) }
                    }
                }
                runStart = runEnd
            } else {
                runStart += 1
            }
        }

        // Pass 2: Single-paragraph pull-quote deduplication
        for i in paragraphs.indices where !indicesToRemove.contains(i) {
            let p = paragraphs[i]
            if PDFInlineFigureMarker.isFigureBlock(p) { continue }
            let words = norms[i].split(separator: " ")
            guard words.count >= 6 && words.count <= 48 else { continue }

            // Use an interior window (ignoring opening/closing quote marks or truncated first/last word)
            let probeWords = words.count >= 8 ? Array(words[1..<(words.count - 1)]) : Array(words)
            let probe = probeWords.joined(separator: " ")
            guard probe.count >= 30 else { continue }

            for j in paragraphs.indices where j != i && !indicesToRemove.contains(j) {
                guard norms[j].count > norms[i].count + 12 else { continue }
                if norms[j].contains(probe) {
                    indicesToRemove.insert(i)
                    break
                }
            }
        }

        guard !indicesToRemove.isEmpty else { return paragraphs }

        var result: [String] = []
        for (idx, p) in paragraphs.enumerated() {
            if indicesToRemove.contains(idx) { continue }
            // If removing a pull-quote brought two halves of a split sentence together, stitch them!
            if let prev = result.last,
               !PDFInlineFigureMarker.isFigureBlock(prev),
               !PDFInlineFigureMarker.isFigureBlock(p),
               let prevLast = prev.trimmingCharacters(in: .whitespaces).last,
               ![".", "?", "!", "”", "\"", "’", "♦", ":"].contains(prevLast),
               let nextFirst = p.trimmingCharacters(in: .whitespaces).first,
               nextFirst.isLowercase {
                result[result.count - 1] = prev + " " + p
            } else {
                result.append(p)
            }
        }
        return result
    }

    // MARK: - Tier 2: Surgical On-Device FoundationModels Pass (iOS 26+)

    private func polishFlaggedAnomaliesWithFoundationModels(_ paragraphs: [String]) async -> [String] {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await runFoundationModelPass(paragraphs)
        }
        #endif
        return paragraphs
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private func runFoundationModelPass(_ input: [String]) async -> [String] {
        let model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        guard model.isAvailable else { return input }

        var paragraphs = input
        var budgetRemaining = 10

        // 1. Repair decapitated opening paragraphs where a graphic drop cap vanished (e.g., "n January 3, 2025...")
        for idx in 0..<min(8, paragraphs.count) where budgetRemaining > 0 {
            let p = paragraphs[idx]
            guard !PDFInlineFigureMarker.isFigureBlock(p),
                  p.count >= 45,
                  let firstChar = p.first, firstChar.isLowercase else { continue }
            let firstToken = String(p.prefix(while: { $0.isLetter }))
            // Only flag when the previous paragraph is missing or was a headline/byline (NOT mid-sentence continuation)
            let prevIsHeaderOrEmpty: Bool = {
                guard idx > 0 else { return true }
                let prev = paragraphs[idx - 1]
                return prev.count <= 90 || prev == prev.uppercased() || prev.hasPrefix("BY ") || PDFInlineFigureMarker.isFigureBlock(prev)
            }()
            guard prevIsHeaderOrEmpty, !firstToken.isEmpty, !isValidEnglishWord(firstToken) else { continue }

            budgetRemaining -= 1
            let snippet = String(p.prefix(160))
            do {
                let session = LanguageModelSession(
                    model: model,
                    instructions: "You repair missing decorative drop-cap initial letters at the start of magazine paragraphs. Return ONLY the single complete capitalized first word."
                )
                let response = try await session.respond(
                    to: "A magazine PDF dropped the first capital letter of this opening paragraph: \"\(snippet)\". What is the complete first word?",
                    generating: DropCapRepairOutput.self
                )
                let restored = response.content.restoredFirstWord.trimmingCharacters(in: .whitespacesAndNewlines)
                // Strict guard: restored word must end with the exact decapitated suffix and be 1-2 letters longer
                if restored.count == firstToken.count + 1,
                   restored.first?.isUppercase == true,
                   restored.lowercased().hasSuffix(firstToken.lowercased()),
                   isValidEnglishWord(restored) {
                    paragraphs[idx] = restored + String(p.dropFirst(firstToken.count))
                }
            } catch {
                // Guardrail refusal or context error -> keep deterministic text untouched
            }
        }

        // 2. Check ambiguous short blocks sandwiched inside an unfinished sentence
        var removeIndices: Set<Int> = []
        if paragraphs.count >= 3 {
            for idx in 1..<(paragraphs.count - 1) where budgetRemaining > 0 {
                let prev = paragraphs[idx - 1]
                let mid = paragraphs[idx]
                let next = paragraphs[idx + 1]
                guard !PDFInlineFigureMarker.isFigureBlock(prev),
                      !PDFInlineFigureMarker.isFigureBlock(mid),
                      !PDFInlineFigureMarker.isFigureBlock(next),
                      prev != prev.uppercased(),
                      !prev.uppercased().hasPrefix("BY "),
                      mid.count >= 8, mid.count <= 200,
                      let prevLast = prev.trimmingCharacters(in: .whitespaces).last,
                      ![".", "?", "!", "”", "\"", "’", "♦", ":"].contains(prevLast),
                      let nextFirst = next.trimmingCharacters(in: .whitespaces).first,
                      nextFirst.isLowercase else { continue }

                budgetRemaining -= 1
                do {
                    let session = LanguageModelSession(
                        model: model,
                        instructions: "Determine if a short block of text between two halves of a sentence is a magazine layout interruption (caption, pull-quote, ad, header, or sidebar) rather than body prose."
                    )
                    let prompt = """
                    Before: "...\(String(prev.suffix(110)))"
                    Middle block: "\(mid)"
                    After: "\(String(next.prefix(110)))..."
                    """
                    let response = try await session.respond(
                        to: prompt,
                        generating: SandwichedBlockClassification.self
                    )
                    if response.content.isInterruptionNotBody {
                        removeIndices.insert(idx)
                    }
                } catch {
                    // Keep deterministic block on refusal
                }
            }
        }

        if !removeIndices.isEmpty {
            var stitched: [String] = []
            for (idx, p) in paragraphs.enumerated() {
                if removeIndices.contains(idx) { continue }
                if let prev = stitched.last,
                   !PDFInlineFigureMarker.isFigureBlock(prev),
                   !PDFInlineFigureMarker.isFigureBlock(p),
                   prev != prev.uppercased(),
                   !prev.uppercased().hasPrefix("BY "),
                   let prevLast = prev.trimmingCharacters(in: .whitespaces).last,
                   ![".", "?", "!", "”", "\"", "’", "♦", ":"].contains(prevLast),
                   let nextFirst = p.trimmingCharacters(in: .whitespaces).first,
                   nextFirst.isLowercase {
                    stitched[stitched.count - 1] = prev + " " + p
                } else {
                    stitched.append(p)
                }
            }
            paragraphs = stitched
        }

        // 3. Repair individual paragraphs that STILL have >= 3 lowercase non-dictionary garbage tokens after Tier 1
        for idx in paragraphs.indices where budgetRemaining > 0 {
            let p = paragraphs[idx]
            guard !PDFInlineFigureMarker.isFigureBlock(p), p.count >= 60, p.count <= 1400 else { continue }
            let beforeErrors = countLowercaseGarbageTokens(in: p)
            guard beforeErrors >= 3 else { continue }

            budgetRemaining -= 1
            do {
                let session = LanguageModelSession(
                    model: model,
                    instructions: "Fix ONLY PDF extraction errors (broken spacing inside words, stuttered duplicate tokens, or dropped ligatures) in the given magazine paragraph. Do NOT paraphrase, rewrite, or change the author's wording."
                )
                let response = try await session.respond(
                    to: p,
                    generating: GarbledParagraphRepairOutput.self
                )
                let candidate = response.content.repairedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if passesPreservationGuard(original: p, candidate: candidate, beforeErrors: beforeErrors) {
                    paragraphs[idx] = candidate
                }
            } catch {
                // Keep deterministic text on guardrail refusal or error
            }
        }

        return paragraphs
    }

    private func countLowercaseGarbageTokens(in text: String) -> Int {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        var misses = 0
        for tok in tokens {
            let core = tok.trimmingCharacters(in: .punctuationCharacters)
            guard core.count >= 2,
                  core.allSatisfy(\.isLowercase) else { continue }
            if !isValidEnglishWord(core) {
                misses += 1
            }
        }
        return misses
    }

    /// Strict verification so an LLM can never silently paraphrase, truncate, or hallucinate magazine prose.
    private func passesPreservationGuard(original: String, candidate: String, beforeErrors: Int) -> Bool {
        guard !candidate.isEmpty else { return false }
        let lenRatio = Double(candidate.count) / Double(max(1, original.count))
        guard lenRatio >= 0.85 && lenRatio <= 1.15 else { return false }

        let afterErrors = countLowercaseGarbageTokens(in: candidate)
        guard afterErrors < beforeErrors else { return false }

        // Require >= 82% exact word overlap (normalized lowercase alphanumeric)
        func wordBag(_ s: String) -> Set<String> {
            Set(s.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 })
        }
        let origWords = wordBag(original)
        let candWords = wordBag(candidate)
        guard !origWords.isEmpty else { return false }
        let overlap = Double(origWords.intersection(candWords).count) / Double(origWords.count)
        return overlap >= 0.82
    }
    #endif
}
