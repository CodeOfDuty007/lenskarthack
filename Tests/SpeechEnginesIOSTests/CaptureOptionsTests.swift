import Testing
@testable import SpeechEnginesIOS

@Test func previewTimingRespondsToHeatAndPowerWithoutSwitchingLanguages() {
    for language in WhisperLanguage.allCases {
        let normal = language.previewStepMS(savingPower:false, critical:false)
        let low = language.previewStepMS(savingPower:true, critical:false)
        #expect(normal == (language.usesTurboPreview ? 2_000 : 1_000))
        #expect(low == normal + 1_000)
        #expect(language.previewStepMS(savingPower:false, critical:true) == 4_000)
        #expect(language.previewStepMS(savingPower:true, critical:true) == 4_000)
    }
}

@Test func glassesRequireAnIdentifiedBluetoothMicrophone() {
    for name in ["B by Lenskart", "Lenskart B", "B by Lenskart - 004A", "Lenskart-B", "BbyLenskart"] {
        #expect(RecordingInput.external(name: name, bluetooth: true) == .glasses)
        #expect(RecordingInput.external(name: name, bluetooth: false) == .accessory(name))
    }
    for name in ["AirPods Pro", "B", "Lenskart", "Lenskart earbuds", "B by Somebody Else", "Some Lenskart B"] {
        #expect(RecordingInput.external(name: name, bluetooth: true) == .accessory(name))
    }
    #expect(RecordingInput.external(name: "", bluetooth: true) == .accessory("Bluetooth microphone"))
}

@Test func languageControlsUseKnownWhisperLanguages() {
    #expect(WhisperLanguage.automatic.decoderCode == "auto")
    #expect(WhisperLanguage.english.decoderCode == "en")
    #expect(WhisperLanguage.hindi.decoderCode == "hi")
    #expect(WhisperLanguage.hinglish.decoderCode == "hi")
    #expect(WhisperLanguage.hinglish.stylePrompt?.contains("English") == true)
    #expect(WhisperLanguage.hinglish.usesTurboPreview)
    #expect(WhisperLanguage.hindi.usesTurboPreview)
    #expect(!WhisperLanguage.automatic.usesTurboPreview)
    #expect(WhisperLanguage.allCases.filter { $0.stylePrompt != nil } == [.hinglish])
    #expect(WhisperLanguage.allCases.allSatisfy { $0.decoderCode == "auto" || $0.decoderCode.count == 2 })
}
