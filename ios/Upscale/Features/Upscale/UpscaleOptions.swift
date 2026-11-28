//
//  UpscaleOption.swift
//  Upscaler
//
//  Created by Giovanni Di Nisio on 18/12/2025.
//

import Foundation
import UniformTypeIdentifiers

struct UpscaleOptions: Equatable {
    enum OutputFormat: String, CaseIterable, Identifiable {
        case png
        case jpeg
        case heif

        var id: String { rawValue }

        var fileExtension: String {
            switch self {
            case .png: return "png"
            case .jpeg: return "jpg"
            case .heif: return "heic"
            }
        }

        var utType: UTType {
            switch self {
            case .png: return .png
            case .jpeg: return .jpeg
            case .heif: return .heic
            }
        }

        var supportsQuality: Bool {
            switch self {
            case .png: return false
            case .jpeg, .heif: return true
            }
        }

        var displayName: String {
            switch self {
            case .png: return "PNG"
            case .jpeg: return "JPEG"
            case .heif: return "HEIF"
            }
        }
    }

    enum AIQualityMode: String, CaseIterable, Identifiable {
        case fast
        case balanced
        case ultra

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .fast: return "Fast"
            case .balanced: return "Balanced"
            case .ultra: return "Ultra"
            }
        }

        var description: String {
            switch self {
            case .fast:
                return "Single-pass upscale with basic sharpening. Fastest option."
            case .balanced:
                return "Restoration + upscale with 4-view TTA, gradient-blended tiling, and multi-stage post-processing."
            case .ultra:
                return "Full 8-view TTA ensemble with denoising, local contrast enhancement, and maximum detail recovery."
            }
        }
    }

    var scale: Double = 2.0
    var outputFormat: OutputFormat = .png
    var outputQuality: Double = 0.92
    var applySharpen: Bool = true
    var aiQualityMode: AIQualityMode = .balanced
    var postProcessingIntensity: Double = 0.7

    mutating func clampScale(minimum: Double = 1.0, maximum: Double = 6.0) {
        scale = Swift.max(minimum, Swift.min(scale, maximum))
    }
}
