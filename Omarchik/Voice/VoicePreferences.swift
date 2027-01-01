import Foundation
import Observation

enum VoiceTranscriptionMode: String, Sendable, Equatable, Codable, CaseIterable {
    case smart
    case verbatim
}

struct VoiceTranscriptionOptions: Sendable, Equatable {
    let mode: VoiceTranscriptionMode
    let customVocabulary: [String]

    init(mode: VoiceTranscriptionMode = .smart, customVocabulary: [String] = []) {
        self.mode = mode
        self.customVocabulary = customVocabulary
    }
}

enum VoicePreferencesError: Error, Equatable, Sendable, LocalizedError {
    case emptyAPIKey
    case credentialsUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyAPIKey:
            "Enter a Gemini API key before saving."
        case .credentialsUnavailable:
            "Unable to access Keychain for the Gemini API key."
        }
    }
}

enum VoicePreferences {
    static let keychainService = "dev.yachmenev.omarchik.voice"
    static let keychainInstallKey = "voice.install.initialized"
    static let apiKeyAccount = "gemini-api-key"

    // Provisional evaluation control defaults keys (isolated for easy removal).
    static let smartCleanupDefaultsKey = "voice.smartCleanup"
    static let customVocabularyDefaultsKey = "voice.customVocabulary"

    static let maxVocabularyTerms = 1_000
    static let maxVocabularyUTF8Bytes = 32 * 1_024
    static let maxRawVocabularyUTF8Bytes = maxVocabularyUTF8Bytes

    static func clampRawVocabulary(_ raw: String) -> String {
        var rawUTF8Bytes = 0
        var seen: Set<String> = []
        var termCount = 0
        var termUTF8Bytes = 0
        var tokenStart = raw.startIndex
        var lastAcceptedEnd = raw.startIndex
        var index = raw.startIndex

        func acceptToken(in range: Range<String.Index>) -> Bool {
            guard range.lowerBound < range.upperBound else { return true }
            let trimmed = raw[range].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            guard seen.insert(trimmed).inserted else {
                lastAcceptedEnd = range.upperBound
                return true
            }
            guard termCount < maxVocabularyTerms else { return false }
            let bytes = trimmed.utf8.count
            guard termUTF8Bytes + bytes <= maxVocabularyUTF8Bytes else { return false }
            termCount += 1
            termUTF8Bytes += bytes
            lastAcceptedEnd = range.upperBound
            return true
        }

        while index < raw.endIndex {
            let character = raw[index]
            let characterBytes = character.utf8.count
            if rawUTF8Bytes + characterBytes > maxRawVocabularyUTF8Bytes {
                if tokenStart < index, termCount > 0 { return String(raw[..<lastAcceptedEnd]) }
                return String(raw[..<index])
            }
            rawUTF8Bytes += characterBytes
            let nextIndex = raw.index(after: index)
            if isVocabularySeparator(character) {
                guard acceptToken(in: tokenStart..<index) else { return String(raw[..<lastAcceptedEnd]) }
                tokenStart = nextIndex
            }
            index = nextIndex
        }
        guard acceptToken(in: tokenStart..<raw.endIndex) else { return String(raw[..<lastAcceptedEnd]) }
        return raw
    }

    static func parseVocabulary(_ raw: String) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        var totalUTF8Bytes = 0
        var tokenStart = raw.startIndex
        var index = raw.startIndex

        func appendToken(in range: Range<String.Index>) -> Bool {
            guard range.lowerBound < range.upperBound else { return true }
            let trimmed = raw[range].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return true }
            guard result.count < maxVocabularyTerms else { return false }
            let termBytes = trimmed.utf8.count
            guard totalUTF8Bytes + termBytes <= maxVocabularyUTF8Bytes else { return false }
            result.append(trimmed)
            totalUTF8Bytes += termBytes
            return true
        }

        while index < raw.endIndex {
            if isVocabularySeparator(raw[index]) {
                guard appendToken(in: tokenStart..<index) else { return result }
                index = raw.index(after: index)
                tokenStart = index
            } else {
                index = raw.index(after: index)
            }
        }
        _ = appendToken(in: tokenStart..<raw.endIndex)
        return result
    }

    private static func isVocabularySeparator(_ character: Character) -> Bool {
        character == "," || character.isNewline
    }

    static func boundVocabulary(_ terms: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        var totalUTF8Bytes = 0
        for rawTerm in terms {
            let trimmed = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            guard result.count < maxVocabularyTerms else { break }
            let termBytes = trimmed.utf8.count
            guard totalUTF8Bytes + termBytes <= maxVocabularyUTF8Bytes else { break }
            result.append(trimmed)
            totalUTF8Bytes += termBytes
        }
        return result
    }
}

@MainActor
@Observable
final class VoicePreferencesStore {
    @ObservationIgnored private let credentials: any CredentialStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var installPrepared = false

    private(set) var hasAPIKey = false
    private(set) var credentialError: String?

    // MARK: - Provisional evaluation controls

    var smartCleanup: Bool {
        didSet {
            defaults.set(smartCleanup, forKey: VoicePreferences.smartCleanupDefaultsKey)
        }
    }

    var customVocabulary: String {
        didSet {
            let clamped = VoicePreferences.clampRawVocabulary(customVocabulary)
            if clamped != customVocabulary {
                customVocabulary = clamped
                return
            }
            defaults.set(clamped, forKey: VoicePreferences.customVocabularyDefaultsKey)
        }
    }

    init(
        credentials: any CredentialStore = KeychainCredentials(
            service: VoicePreferences.keychainService,
            installKey: VoicePreferences.keychainInstallKey
        ),
        defaults: UserDefaults = .standard,
        eagerLoad: Bool = true
    ) {
        self.credentials = credentials
        self.defaults = defaults
        if let storedSmart = defaults.object(forKey: VoicePreferences.smartCleanupDefaultsKey) as? Bool {
            smartCleanup = storedSmart
        } else {
            smartCleanup = true
        }
        let storedVocabulary = defaults.string(forKey: VoicePreferences.customVocabularyDefaultsKey) ?? ""
        let clampedVocabulary = VoicePreferences.clampRawVocabulary(storedVocabulary)
        customVocabulary = clampedVocabulary
        if clampedVocabulary != storedVocabulary {
            defaults.set(clampedVocabulary, forKey: VoicePreferences.customVocabularyDefaultsKey)
        }
        if eagerLoad {
            _ = try? apiKey()
        }
    }

    var transcriptionOptions: VoiceTranscriptionOptions {
        VoiceTranscriptionOptions(
            mode: smartCleanup ? .smart : .verbatim,
            customVocabulary: VoicePreferences.parseVocabulary(customVocabulary)
        )
    }

    func apiKey() throws -> String? {
        try ensureInstallPrepared()
        do {
            guard let data = try credentials.read(VoicePreferences.apiKeyAccount),
                let value = String(bytes: data, encoding: .utf8)
            else {
                hasAPIKey = false
                credentialError = nil
                return nil
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = trimmed.isEmpty ? nil : trimmed
            hasAPIKey = resolved != nil
            credentialError = nil
            return resolved
        } catch {
            hasAPIKey = false
            credentialError = VoicePreferencesError.credentialsUnavailable.localizedDescription
            throw error
        }
    }

    func saveAPIKey(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw VoicePreferencesError.emptyAPIKey }
        try ensureInstallPrepared()
        do {
            try credentials.save(Data(trimmed.utf8), account: VoicePreferences.apiKeyAccount)
            hasAPIKey = true
            credentialError = nil
        } catch {
            credentialError = VoicePreferencesError.credentialsUnavailable.localizedDescription
            throw error
        }
    }

    func clearAPIKey() throws {
        try ensureInstallPrepared()
        do {
            try credentials.remove(VoicePreferences.apiKeyAccount)
            hasAPIKey = false
            credentialError = nil
        } catch {
            credentialError = VoicePreferencesError.credentialsUnavailable.localizedDescription
            throw error
        }
    }

    private func ensureInstallPrepared() throws {
        guard !installPrepared else { return }
        do {
            try credentials.prepareInstall()
            installPrepared = true
            credentialError = nil
        } catch {
            hasAPIKey = false
            credentialError = VoicePreferencesError.credentialsUnavailable.localizedDescription
            throw error
        }
    }
}
