/// The persisted choice is captured once per meeting. A decoder may be warmed
/// up earlier, but no setting change can switch languages halfway through a take.
public enum WhisperLanguage: String, CaseIterable, Sendable {
    case automatic = "auto"
    case english = "en"
    case hindi = "hi"
    case hinglish = "hi-en"
    case kannada = "kn"
    case tamil = "ta"
    case telugu = "te"
    case malayalam = "ml"
    case marathi = "mr"
    case bengali = "bn"
    case gujarati = "gu"
    case punjabi = "pa"
    case urdu = "ur"
    case arabic = "ar"
    case french = "fr"
    case german = "de"
    case japanese = "ja"
    case mandarin = "zh"
    case portuguese = "pt"
    case spanish = "es"

    /// Whisper has a Hindi mode. Mixed-script English is encouraged with
    /// a style prompt, never by inventing a language ID or translating text.
    public var decoderCode: String { self == .hinglish ? "hi" : rawValue }

    var usesHindiDecoder: Bool { self == .hindi || self == .hinglish }

    var stylePrompt: String? {
        self == .hinglish
            ? "ये conversation Hindi और English में है। Mixed words जैसे phone, work, time natural English में ही लिखें."
            : nil
    }

    /// A critical device still gets a new preview at least every half
    /// window when the decoder keeps up. The saved recording is unaffected.
    func previewStepMS(savingPower: Bool, critical: Bool) -> Int {
        if critical { return 4_000 }
        return usesTurboPreview ? (savingPower ? 3_000 : 2_000) : (savingPower ? 2_000 : 1_000)
    }

    /// The small multilingual model sometimes loops or loses entire clauses
    /// on short Indic-language previews. Share the final actor for these modes.
    public var usesTurboPreview: Bool {
        switch self {
        case .hindi, .hinglish, .kannada, .tamil, .telugu, .malayalam, .marathi,
             .bengali, .gujarati, .punjabi, .urdu: return true
        default: return false
        }
    }
}
