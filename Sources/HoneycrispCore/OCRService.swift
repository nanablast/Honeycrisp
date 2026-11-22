import Foundation
import CoreGraphics
import Vision

public enum OCRService {
    private struct OCRPass: Sendable {
        let name: String
        let languages: [String]?
        let automaticallyDetectsLanguage: Bool
        let usesLanguageCorrection: Bool
    }

    // Aligned with ClipMaster's multi-pass CJK + Japanese + English Vision OCR strategy.
    private static let ocrPasses: [OCRPass] = [
        OCRPass(
            name: "mixed-cjk",
            languages: ["zh-Hans", "zh-Hant", "ja-JP", "en-US"],
            automaticallyDetectsLanguage: false,
            usesLanguageCorrection: true
        ),
        OCRPass(
            name: "jp-priority",
            languages: ["ja-JP", "zh-Hans", "zh-Hant", "en-US"],
            automaticallyDetectsLanguage: false,
            usesLanguageCorrection: false
        ),
        OCRPass(
            name: "jp-only",
            languages: ["ja-JP"],
            automaticallyDetectsLanguage: false,
            usesLanguageCorrection: false
        ),
        OCRPass(
            name: "auto-fallback",
            languages: nil,
            automaticallyDetectsLanguage: true,
            usesLanguageCorrection: false
        )
    ]

    public static func recognizeText(in image: CGImage) throws -> String {
        for pass in ocrPasses {
            try Task.checkCancellation()
            if let text = recognize(cgImage: image, pass: pass) {
                return text
            }
        }
        return ""
    }

    private static func recognize(cgImage: CGImage, pass: OCRPass) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = pass.usesLanguageCorrection
        request.automaticallyDetectsLanguage = pass.automaticallyDetectsLanguage
        if let languages = pass.languages {
            request.recognitionLanguages = languages
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else {
            return nil
        }

        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}
