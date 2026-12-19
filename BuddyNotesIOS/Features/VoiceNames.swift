import Foundation

/// Names are hints for a known speaker, never a means of assigning a voice
/// to uncertain speech. Only the first clause can introduce the person.
struct VoiceNames {
    private(set) var names: [String:String] = [:]
    private(set) var origins: [String:String] = [:]

    init(introductions: [String:[String]] = [:], matches: [String:String] = [:]) {
        var chosen: [String:String] = [:]
        var evidence: [String:String] = [:]
        var claimants: [String:Set<String>] = [:]
        for speaker in Set(introductions.keys).union(matches.keys) {
            let spoken = introductions[speaker] ?? []
            let proposals = spoken + [matches[speaker]].compactMap { $0 }
            // A disputed introduction still makes that name ambiguous for
            // another speaker, even when this label receives no suggestion.
            for name in proposals {
                claimants[name.lowercased(), default: []].insert(speaker)
            }
            guard let first = proposals.first, proposals.allSatisfy({ $0.caseInsensitiveCompare(first) == .orderedSame })
            else { continue }
            chosen[speaker] = matches[speaker] ?? first
            evidence[speaker] = spoken.isEmpty ? "voice" : "introduction"
        }
        for (speaker, name) in chosen where claimants[name.lowercased()]?.count == 1 {
            names[speaker] = name
            origins[speaker] = evidence[speaker]
        }
    }

    private static let introduction: [(NSRegularExpression, Bool)] = {
        let greeting = #"(?:(?:hi|hey|hello|namaste|namaskar|नमस्ते|हेलो|नमस्कार)(?: everyone| all)?[ ,.!।-]+)"#
        let word = #"[\p{L}][\p{L}\p{M}'’-]*"#
        let name = "(\(word)(?: \(word))?)"
        let end = #"(?=$|[,.!।。]| (?:from|and|aur|और|here)(?:\b|$))"#
        let patterns: [(String,Bool)] = [
            ("^\(greeting)?my name(?: is|'s) \(name)\(end)", false),
            ("^\(greeting)?(?:i'm|i am) \(name)\(end)", true),
            ("^\(greeting)?(?:this is )?\(name) speaking\(end)", true),
            ("^\(greeting)this is \(name)\(end)", true),
            ("^\(greeting)?(?:mera na{1,2}m|मेरा नाम) \(name) (?:hai|है)\(end)", false),
            ("^\(greeting)?(?:main|mein|मैं) \(name)(?: bol rah[ai]| बोल रह[ाी])? (?:hoon|hun|hu|हूँ|हूं)\(end)", true)
        ]
        return patterns.compactMap { pattern, capital in
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
            return (expression, capital)
        }
    }()

    private static let nonNames: Set<String> = {
        let words = """
            a about actually all also am an and angry available back busy calling checking done fine
            first for free from going good great happy hello here hey hi home i in late leading me meeting my next
            no not now office ok okay on online only out please ready responsible right sorry speaker
            speaking still sure taking team the there this today tomorrow true up we well with working yes
            ab abhi achha accha aur bahar ghar idhar nahi nahin namaste namaskar office se taiyar theek yahan
            अभी अच्छा और कल घर ठीक तैयार नहीं नमस्ते नमस्कार हेलो यहाँ यहां बाहर व्यस्त साथ से हूँ हूं
            """
        return Set(words.split(whereSeparator: \.isWhitespace).map(String.init))
    }()

    // “I'm …” and “this is …” can introduce a role or a description.
    // Match common titles directly. Capital letters alone would reject
    // people's initials and names transcribed entirely in uppercase.
    private static let roles: Set<String> = [
        "qa", "hr", "pm", "vp", "svp", "ceo", "cto", "cfo", "coo", "cio", "cmo", "ciso",
        "admin", "assistant", "coordinator", "designer", "developer", "director", "engineer",
        "founder", "intern", "manager", "moderator", "presenter", "support", "teacher",
        "इंजीनियर", "मैनेजर", "शिक्षक", "सीईओ"
    ]
    // Apply these only at the start. A surname such as French is valid.
    private static let descriptions: Set<String> = [
        "excited", "important", "interested", "concerned", "confused", "delighted", "tired",
        "unable", "unavailable", "urgent", "very", "really", "extremely",
        "canadian", "american", "british", "indian", "australian", "french", "german", "spanish",
        "उत्साहित", "खुश", "परेशान", "उपलब्ध", "भारतीय", "कनाडाई"
    ]

    static func introducedName(in text: String) -> String? {
        let input = text.prefix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "’", with: "'")
        let all = NSRange(input.startIndex..., in: input)
        for (rule, requiresCapital) in introduction {
            guard let match = rule.firstMatch(in: input, range: all),
                  let range = Range(match.range(at: 1), in: input) else { continue }
            let raw = String(input[range])
            let words = raw.split(separator: " ")
            let folded = words.map { $0.lowercased() }
            if requiresCapital, let first = folded.first,
               descriptions.contains(first) || !roles.isDisjoint(with: folded) { continue }
            guard raw.count <= 48, zip(words, folded).allSatisfy({ word, lower in
                guard let first = word.first, let last = word.last, word.count >= 2,
                      last.isLetter, !nonNames.contains(lower), !lower.hasSuffix("'s")
                else { return false }
                // Keep the verb guard for implicit introductions without
                // discarding short names like Ming or an explicit surname.
                if lower.hasSuffix("ing") && word.count > 4 && (requiresCapital || words.count == 1) { return false }
                return !requiresCapital || !first.isLowercase
            }) else { continue }
            return words.map { word in
                word.first?.isLowercase == true ? word.prefix(1).uppercased() + String(word.dropFirst()) : String(word)
            }.joined(separator: " ")
        }
        return nil
    }
}
