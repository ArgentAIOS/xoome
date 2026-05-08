import Foundation

struct Paragraph: Codable, Identifiable, Hashable {
    var id = UUID()
    var speaker: Int
    var text: String

    enum CodingKeys: String, CodingKey {
        case speaker, text
    }
}

enum TranscriptSource: String, Codable, Hashable {
    case manual    // file upload, drag-drop, or live recording from this app
    case pendant   // synced from the BLE pendant's NAND
}

enum PendantSyncStatus: String, Codable, Hashable {
    case pending    // file known on device, not yet downloaded
    case downloaded // bytes on disk, transcription not yet started
    case synced     // transcribed
    case failed     // download or transcription error; retry next connect
}

struct TranscriptRecord: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var title: String
    var sourcePath: String?
    var audioPath: String?
    var audioMime: String?
    var createdAt: Date = Date()
    var updatedAt: Date?
    var duration: Double = 0
    var diarized: Bool = true
    var paragraphs: [Paragraph] = []
    var speakerNames: [String: String] = [:]
    var notes: String = ""
    var notesModel: String?
    var notesGeneratedAt: Date?
    var summaryMarkdown: String?
    var summaryModel: String?
    var summaryGeneratedAt: Date?
    var actionItems: ActionItems?
    var actionItemsModel: String?
    var actionItemsGeneratedAt: Date?

    // Pendant integration (Stage 2)
    var source: TranscriptSource = .manual
    var pendantRecordingId: String? = nil
    var pendantSyncedAt: Date? = nil
    var pendantSyncStatus: PendantSyncStatus? = nil
}

struct ActionItem: Codable, Hashable {
    var action: String
    var context: String
    var due: String?
}

struct ActionItems: Codable, Hashable {
    var team: [ActionItem] = []
    var byPerson: [String: [ActionItem]] = [:]
}

struct AppConfig: Codable {
    var deepgramApiKey: String = ""
    var anthropicApiKey: String = ""
    var anthropicModel: String = "claude-haiku-4-5-20251001"
    var customModelEnabled: Bool = false
    var customModelId: String = ""
    var customEndpoint: String = ""
    var customApiKey: String = ""
    var defaultOutputDir: String = ""
    var defaultFormat: String = "md"
    var defaultNumSpeakers: String = "auto"
    var autoSave: Bool = true
    var pendantEnabled: Bool = false  // off by default — pendant is a secondary use case
    var pendantAutoStreamRealtime: Bool = false  // even when enabled, only sync NAND on demand
}

enum CaptureMode: Equatable {
    case systemOnly
    case micOnly(deviceUID: String?)
    case mixed(micDeviceUID: String?)
}

struct AudioInputDevice: Identifiable, Hashable {
    let id: String  // device UID
    let name: String
    let isDefault: Bool
}
