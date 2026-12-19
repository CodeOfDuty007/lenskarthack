import Foundation

func isCurrencySymbol(_ character: Character) -> Bool {
    character.unicodeScalars.first?.properties.generalCategory == .currencySymbol
}

/// Currency symbols and leading signs are meaningful next to a number.
func isAmountPrefix(_ text: String) -> Bool {
    if text == "rs" || text == "rs." { return true }
    guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return false }
    return scalar.properties.generalCategory == .currencySymbol || "+−-".unicodeScalars.contains(scalar)
}

/// Comparison keys only. Retain Indic combining marks and distinguish
/// decimal points and clock separators from incidental punctuation.
func lexicalWords(_ text: String) -> [String] {
    let characters = Array(text.lowercased())
    var result: [String] = []
    var current = ""
    var prefix = ""
    for (index, character) in characters.enumerated() {
        if character.isLetter || character.isNumber {
            if character.isNumber && current.isEmpty { current = prefix }
            if character.isLetter && prefix.first.map(isCurrencySymbol) == true {
                result.append(prefix)
            }
            prefix = ""
            current.append(character)
        } else if character == ".", current.isEmpty, index + 1 < characters.count,
                  characters[index + 1].isNumber {
            current = prefix + "."
            prefix = ""
        } else if character == "%" || isCurrencySymbol(character) {
            if current.last?.isNumber == true {
                current.append(character)
            } else if current.isEmpty, result.last?.last?.isNumber == true,
                      index + 1 == characters.count || !characters[index + 1].isNumber {
                result[result.count - 1].append(character)
            } else if character != "%" {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                prefix.append(character)
            }
        } else if current.isEmpty && isAmountPrefix(String(character)) {
            prefix.append(character)
        } else if character == "'" || character == "’" {
            continue
        } else if [".", ":", ","].contains(character), current.last?.isNumber == true,
                  index + 1 < characters.count, characters[index + 1].isNumber {
            if character != "," { current.append(character) }
        } else {
            if !current.isEmpty {
                result.append(current)
                current = ""
            }
            if !character.isWhitespace { prefix = "" }
        }
    }
    if !current.isEmpty { result.append(current) }
    if prefix.first.map(isCurrencySymbol) == true { result.append(prefix) }
    return result
}

/// D2-v3 keeps currency symbols, signs and percent markers with digit
/// strings. Changing a marker changes one scored word. Incidental punctuation
/// remains ignored. V3 maps Devanagari digits to ASCII, the listed Hindi
/// cardinals 0...99 in Roman/Devanagari to digits, and sau, hazaar, lakh
/// and crore to their scales. A single nonzero cardinal followed by one
/// scale may match one digit string at zero edits. No general transliteration.
/// Currency words adjacent to amounts follow the currencyAliases table.
/// The only other groups are haan/han/हाँ/हां, hoon/hun/हूँ/हूं and
/// hain/हैं. Names or objects homographic with entries can be protected
/// explicitly on both sides. No negation, weekday or task-specific aliases.
/// Freeze this version before viewing output. Never render these keys.
public enum WordErrorScorer {
    /// Frozen worksheet equivalence map identifier.
    public static let version = "D2-v3"

    /// Scoring only. Case and incidental periods are ignored (Rs. → rs).
    /// One such unit before or after a number matches the same symbol.
    /// An absent or changed unit costs one edit for the same numeric value.
    public static let currencyAliases = [
        "rupaye": "₹", "rupees": "₹", "rupaiya": "₹", "rupay": "₹",
        "rs": "₹", "रुपये": "₹", "रुपए": "₹", "₹": "₹", "inr": "₹"
    ]

    /// Roman and Devanagari Hindi forms keyed by lowercase spelling.
    public static let cardinals: [String: Int] = {
        let rows = [
            "shunya,shoonya,शून्य ek,एक do,दो teen,तीन chaar,चार paanch,panch,पाँच,पांच chhe,chhah,छह,छः saat,सात aath,आठ nau,नौ",
            "das,दस gyaarah,gyarah,ग्यारह baarah,barah,बारह terah,तेरह chaudah,चौदह pandrah,पंद्रह,पन्द्रह solah,सोलह satrah,सत्रह atharah,अठारह unnees,unnis,उन्नीस",
            "bees,bis,बीस ikkees,ikkis,इक्कीस baais,bais,बाईस teis,तेईस chaubees,chaubis,चौबीस pachchees,pachchis,pachees,पच्चीस chhabbees,chhabbis,छब्बीस sattais,सत्ताईस atthais,अट्ठाईस untees,untis,उनतीस",
            "tees,tis,तीस ikattis,इकतीस battis,बत्तीस taintis,तैंतीस chauntis,चौंतीस paintis,पैंतीस chhattis,छत्तीस saintis,सैंतीस adtis,अड़तीस untalis,उनतालीस",
            "chaalis,chalis,चालीस iktalis,इकतालीस bayalis,बयालीस taintalis,तैंतालीस chawalis,चवालीस paintalis,पैंतालीस chhiyalis,छियालीस saintalis,सैंतालीस adtalis,अड़तालीस unchaas,उनचास",
            "pachaas,pachas,पचास ikyavan,इक्यावन bavan,बावन tirpan,तिरपन chauvan,चौवन pachpan,पचपन chhappan,छप्पन sattavan,सत्तावन atthavan,अट्ठावन unsath,उनसठ",
            "saath,sath,साठ iksath,इकसठ basath,बासठ tirsath,तिरसठ chaunsath,चौंसठ painsath,पैंसठ chhiyasath,छियासठ sadsath,सड़सठ adsath,अड़सठ unhattar,उनहत्तर",
            "sattar,सत्तर ikhattar,इकहत्तर bahattar,बहत्तर tihattar,तिहत्तर chauhattar,चौहत्तर pachhattar,पचहत्तर chhihattar,छिहत्तर satahattar,सतहत्तर athahattar,अठहत्तर unasi,उनासी",
            "assi,अस्सी ikyasi,इक्यासी bayasi,बयासी tirasi,तिरासी chaurasi,चौरासी pachasi,पचासी chhiyasi,छियासी sattasi,सत्तासी atthasi,अट्ठासी navasi,नवासी",
            "nabbe,नब्बे ikyanave,इक्यानवे banave,बानवे tiranave,तिरानवे chauranave,चौरानवे pachanave,पचानवे chhiyanave,छियानवे sattanave,सत्तानवे atthanave,अट्ठानवे ninyanave,निन्यानवे"
        ]
        var result: [String: Int] = [:]
        for (tens, row) in rows.enumerated() {
            for (ones, forms) in row.split(separator: " ").enumerated() {
                for form in forms.split(separator: ",") {
                    result[String(form)] = tens * 10 + ones
                }
            }
        }
        return result
    }()

    /// Scale words used alone or after a cardinal from 1 through 99.
    public static let scales = [
        "sau": 100, "सौ": 100, "hazaar": 1000, "hazar": 1000, "hajaar": 1000, "hajar": 1000,
        "हजार": 1000, "हज़ार": 1000, "lakh": 100_000, "laakh": 100_000, "लाख": 100_000,
        "crore": 10_000_000, "karod": 10_000_000, "करोड़": 10_000_000
    ]

    /// Additional spelling aliases for scoring only.
    public static let spellings = [
        "han": "haan", "हाँ": "haan", "हां": "haan",
        "hun": "hoon", "हूँ": "hoon", "हूं": "hoon", "हैं": "hain"
    ]

    /// Minimum word edits and the original reference denominator.
    public struct Score: Equatable, Sendable {
        public let referenceWords: Int
        public let substitutions: Int
        public let deletions: Int
        public let insertions: Int
        public var edits: Int { substitutions + deletions + insertions }
        /// Undefined with no reference words. Insertions can take WER above 1.
        public var rate: Double? {
            referenceWords == 0 ? nil : Double(edits) / Double(referenceWords)
        }
    }

    /// Predeclare any names and object words that coincide with map entries.
    /// Protected keys can only match their own case/punctuation variants.
    public static func score(reference: String, hypothesis: String, protectedWords: Set<String> = []) -> Score {
        let protected = Set(protectedWords.flatMap(lexicalWords))
        func keys(_ words: [String]) -> [String] {
            words.map { word in
                // A separate namespace also protects a canonical spelling
                // from aliases on the opposite side of the alignment.
                if protected.contains(word) { return "#" + word }
                if let value = cardinals[word] ?? scales[word] { return String(value) }
                if let spelling = spellings[word] { return spelling }
                return String(word.map { character in
                    guard ("०"..."९").contains(character), let digit = character.wholeNumberValue
                    else { return character }
                    return Character(String(digit))
                })
            }
        }
        let source = lexicalWords(reference)
        let target = lexicalWords(hypothesis)
        // Keep every original word in the edit graph. Optional amount
        // spans preserve the spoken denominator and ordinary deletion costs.
        func amounts(_ words: [String], _ keys: [String]) -> [Int: [AmountSpan]] {
            var result: [Int: [AmountSpan]] = [:]
            func currency(_ index: Int) -> String? {
                guard words.indices.contains(index), !protected.contains(words[index]) else { return nil }
                let word = words[index]
                if let alias = currencyAliases[word] { return alias }
                if word.count == 1, let c = word.first, isCurrencySymbol(c) { return word }
                return nil
            }
            for i in words.indices where !protected.contains(words[i]) {
                var value = keys[i]
                var symbol: String?
                if let first = value.first, isCurrencySymbol(first) {
                    symbol = String(value.removeFirst())
                } else if let last = value.last, isCurrencySymbol(last) {
                    symbol = String(value.removeLast())
                }
                guard value.first?.isNumber == true, !protected.contains(value),
                      !protected.contains(symbol ?? "") else { continue }

                func add(_ number: String, end: Int) {
                    let amount = AmountSpan(start: i, value: number, symbol: symbol)
                    result[end, default: []].append(amount)
                    guard symbol == nil else { return }
                    if let before = currency(i - 1) {
                        result[end, default: []].append(AmountSpan(start: i - 1, value: number, symbol: before))
                    }
                    if let after = currency(end) {
                        result[end + 1, default: []].append(AmountSpan(start: i, value: number, symbol: after))
                    }
                }
                add(value, end: i + 1)
                if i + 1 < words.count, !protected.contains(words[i + 1]),
                   let scale = scales[words[i + 1]], let factor = Int(value), (1...99).contains(factor) {
                    add(String(factor * scale), end: i + 2)
                }
            }
            return result
        }
        let sourceKeys = keys(source), targetKeys = keys(target)
        let edits = wordEdits(sourceKeys, targetKeys, sourceAmounts: amounts(source, sourceKeys),
                              targetAmounts: amounts(target, targetKeys))
        return Score(referenceWords: source.count,
                     substitutions: edits.filter { !$0.source.isEmpty && !$0.target.isEmpty }.count,
                     deletions: edits.filter { $0.target.isEmpty }.count,
                     insertions: edits.filter { $0.source.isEmpty }.count)
    }
}
