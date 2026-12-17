import Foundation

public enum ModelTier: String, Codable, CaseIterable, Sendable {
    case fast, balanced, accurate, cloud
    public var title: String {
        switch self {
        case .fast: return "Fast"
        case .balanced: return "Balanced"
        case .accurate: return "Accurate"
        case .cloud: return "Cloud"
        }
    }
    public var subtitle: String {
        switch self {
        case .fast: return "Quick notes, lowest latency"
        case .balanced: return "Everyday dictation"
        case .accurate: return "Maximum accuracy"
        case .cloud: return "Online, highest accuracy — needs an API key"
        }
    }
    /// Local (on-device whisper.cpp) tiers, excluding the cloud tier. The Settings
    /// model list renders these in the normal grouped list; cloud gets its own card.
    public static var localTiers: [ModelTier] { [.fast, .balanced, .accurate] }
}

/// One downloadable whisper.cpp ggml model. The Mac catalog drops the Windows
/// GPU/CPU SKUs and SenseVoice — on Apple Silicon every model runs on Metal, so
/// the only meaningful axis is speed↔accuracy.
public struct ModelSpec: Identifiable, Equatable, Sendable {
    public let id: String          // stable key persisted in settings
    public let displayName: String
    public let fileName: String    // ggml-*.bin (also the on-disk name)
    public let url: String
    public let approxBytes: Int64
    public let sizeDisplay: String
    public let tier: ModelTier
    public let multilingual: Bool
    public let recommended: Bool
    public let detail: String
    /// OpenRouter model slug for a cloud profile; nil for local whisper.cpp models.
    /// Its presence is what makes a profile "cloud" — see `isCloud`.
    public let openRouterModelId: String?

    public init(id: String, displayName: String, fileName: String, url: String,
                approxBytes: Int64, sizeDisplay: String, tier: ModelTier,
                multilingual: Bool, recommended: Bool, detail: String,
                openRouterModelId: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.fileName = fileName
        self.url = url
        self.approxBytes = approxBytes
        self.sizeDisplay = sizeDisplay
        self.tier = tier
        self.multilingual = multilingual
        self.recommended = recommended
        self.detail = detail
        self.openRouterModelId = openRouterModelId
    }

    /// Cloud profiles run against OpenRouter — no local file, download, or GPU.
    public var isCloud: Bool { openRouterModelId != nil }

    public var digest: String? { ModelCatalog.digests[fileName] }
    public var localURL: URL { AppPaths.modelsDir.appendingPathComponent(fileName) }
    public var isDownloaded: Bool {
        if isCloud { return true }   // nothing to download — the model lives on OpenRouter
        guard let size = try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int64
        else { return false }
        // Cheap discovery for existing installs. New downloads also require a digest.
        return size == approxBytes
    }
    public var supportsAutoDetect: Bool { multilingual }
}

public enum ModelCatalog {
    private static let hf = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main"

    // SHA-256 values pinned by Talkty Windows v2.0.0, windows/src/downloads.rs.
    static let digests = [
        "ggml-large-v3-turbo.bin": "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
        "ggml-large-v3-turbo-q5_0.bin": "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        "ggml-large-v3.bin": "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2",
        "ggml-small.en-q5_1.bin": "bfdff4894dcb76bbf647d56263ea2a96645423f1669176f4844a1bf8e478ad30",
        "ggml-small.en.bin": "c6138d6d58ecc8322097e0f987c32f1be8bb0a18532a3f88f734d1bbf9c41e5d",
        "ggml-tiny.en.bin": "921e4cf8686fdd993dcd081a5da5b6c365bfde1162e72b08d75ac75289920b1f",
        "ggml-base.en.bin": "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002",
        "ggml-medium.en.bin": "cc37e93478338ec7700281a7ac30a10128929eb8f427dda2e865faa8f6da4356",
        "ggml-medium.en-q5_0.bin": "76733e26ad8fe1c7a5bf7531a9d41917b2adc0f20f2e4f5531688a8c6cd88eb0",
        "ggml-distil-large-v3.bin": "2883a11b90fb10ed592d826edeaee7d2929bf1ab985109fe9e1e7b4d2b69a298",
    ]

    public static let all: [ModelSpec] = [
        ModelSpec(id: "large-v3-turbo-q5_0", displayName: "Turbo Q5", fileName: "ggml-large-v3-turbo-q5_0.bin",
                  url: "\(hf)/ggml-large-v3-turbo-q5_0.bin", approxBytes: 574_041_195, sizeDisplay: "574 MB",
                  tier: .balanced, multilingual: true, recommended: true, detail: "Low memory · Multilingual"),
        ModelSpec(id: "small.en-q5_1", displayName: "Small Q5", fileName: "ggml-small.en-q5_1.bin",
                  url: "\(hf)/ggml-small.en-q5_1.bin", approxBytes: 190_098_681, sizeDisplay: "190 MB",
                  tier: .fast, multilingual: false, recommended: false, detail: "Compact · English"),
        ModelSpec(id: "medium.en-q5_0", displayName: "Medium Q5", fileName: "ggml-medium.en-q5_0.bin",
                  url: "\(hf)/ggml-medium.en-q5_0.bin", approxBytes: 539_225_533, sizeDisplay: "539 MB",
                  tier: .balanced, multilingual: false, recommended: false, detail: "Compact · English"),
        ModelSpec(id: "distil-large-v3", displayName: "Distil Large v3", fileName: "ggml-distil-large-v3.bin",
                  url: "https://huggingface.co/distil-whisper/distil-large-v3-ggml/resolve/main/ggml-distil-large-v3.bin",
                  approxBytes: 1_519_521_155, sizeDisplay: "1.52 GB", tier: .balanced, multilingual: false,
                  recommended: false, detail: "Distilled · English"),
        ModelSpec(id: "tiny.en", displayName: "Tiny", fileName: "ggml-tiny.en.bin",
                  url: "\(hf)/ggml-tiny.en.bin", approxBytes: 77_704_715, sizeDisplay: "78 MB",
                  tier: .fast, multilingual: false, recommended: false,
                  detail: "English only. Best for quick notes."),
        ModelSpec(id: "base.en", displayName: "Base", fileName: "ggml-base.en.bin",
                  url: "\(hf)/ggml-base.en.bin", approxBytes: 147_964_211, sizeDisplay: "148 MB",
                  tier: .fast, multilingual: false, recommended: false,
                  detail: "English only. Good balance of speed and accuracy."),
        ModelSpec(id: "small.en", displayName: "Small", fileName: "ggml-small.en.bin",
                  url: "\(hf)/ggml-small.en.bin", approxBytes: 487_614_201, sizeDisplay: "488 MB",
                  tier: .balanced, multilingual: false, recommended: false,
                  detail: "English only. Reliable everyday use."),
        ModelSpec(id: "large-v3-turbo", displayName: "Large v3 Turbo", fileName: "ggml-large-v3-turbo.bin",
                  url: "\(hf)/ggml-large-v3-turbo.bin", approxBytes: 1_624_555_275, sizeDisplay: "1.6 GB",
                  tier: .balanced, multilingual: true, recommended: false,
                  detail: "Full Turbo weights · Multilingual"),
        ModelSpec(id: "medium.en", displayName: "Medium", fileName: "ggml-medium.en.bin",
                  url: "\(hf)/ggml-medium.en.bin", approxBytes: 1_533_774_781, sizeDisplay: "1.5 GB",
                  tier: .accurate, multilingual: false, recommended: false,
                  detail: "English only. High accuracy."),
        ModelSpec(id: "large-v3", displayName: "Large v3", fileName: "ggml-large-v3.bin",
                  url: "\(hf)/ggml-large-v3.bin", approxBytes: 3_095_033_483, sizeDisplay: "3.1 GB",
                  tier: .accurate, multilingual: true, recommended: false,
                  detail: "99+ languages. Highest accuracy, slowest."),

        // Cloud (OpenRouter) — opt-in, NOT offline, per-use cost. Local Whisper stays the
        // default. Keep the provider IDs in sync with the Windows 2 speech catalog.
        cloud(id: "cloud-mai-2", name: "MAI Transcribe 2", slug: "microsoft/mai-transcribe-2",
              detail: "Microsoft · Clean text and vocabulary"),
        cloud(id: "cloud-mai-2.5", name: "MAI Transcribe 2.5", slug: "microsoft/mai-transcribe-2.5",
              detail: "Microsoft · Vocabulary hints"),
        cloud(id: "cloud-scribe-v2", name: "Scribe v2", slug: "elevenlabs/scribe-v2",
              detail: "ElevenLabs · Multilingual"),
        cloud(id: "cloud-qwen3-1.7b", name: "Qwen3 ASR 1.7B", slug: "qwen/qwen3-asr-1.7b",
              detail: "Qwen · Multilingual"),
        cloud(id: "cloud-qwen3.1-flash", name: "Qwen Audio 3.1 Flash", slug: "qwen/qwen-audio-3.1-asr-flash",
              detail: "Qwen · Short recordings"),
        cloud(id: "cloud-gpt4o-transcribe", name: "GPT-4o Transcribe", slug: "openai/gpt-4o-transcribe",
              recommended: true, detail: "Top accuracy, robust to accents & technical jargon."),
        cloud(id: "cloud-gpt4o-mini-transcribe", name: "GPT-4o Mini Transcribe", slug: "openai/gpt-4o-mini-transcribe",
              detail: "Fast and inexpensive, strong everyday quality."),
        cloud(id: "cloud-whisper-large-v3", name: "Whisper Large V3", slug: "openai/whisper-large-v3",
              detail: "99+ languages, high accuracy, no local compute."),
        cloud(id: "cloud-whisper-large-v3-turbo", name: "Whisper Large V3 Turbo", slug: "openai/whisper-large-v3-turbo",
              detail: "99+ languages, faster variant."),
    ]

    /// Builds a cloud ModelSpec — no download/file fields apply, so they're stubbed.
    private static func cloud(id: String, name: String, slug: String,
                              recommended: Bool = false, detail: String) -> ModelSpec {
        ModelSpec(id: id, displayName: name, fileName: "", url: "", approxBytes: 0,
                  sizeDisplay: "Cloud", tier: .cloud, multilingual: true,
                  recommended: recommended, detail: detail, openRouterModelId: slug)
    }

    public static let localModels: [ModelSpec] = [
        "large-v3-turbo-q5_0", "large-v3-turbo", "large-v3", "small.en-q5_1", "small.en",
        "tiny.en", "base.en", "medium.en-q5_0", "medium.en", "distil-large-v3"
    ].compactMap { id in all.first { $0.id == id } }

    public static let defaultModelId = "large-v3-turbo-q5_0"

    public static func spec(for id: String) -> ModelSpec {
        // A retired cloud profile must never silently select another paid provider.
        if id == "cloud-qwen3-asr" {
            return cloud(id: id, name: "Qwen3 Flash (retired)", slug: "qwen/qwen3-asr-flash-2026-02-10",
                         detail: "Choose another model")
        }
        return all.first { $0.id == id } ?? all.first { $0.id == defaultModelId }!
    }

    public static func models(in tier: ModelTier) -> [ModelSpec] {
        all.filter { $0.tier == tier }
    }

    public static var cloudModels: [ModelSpec] { all.filter { $0.isCloud } }
}
