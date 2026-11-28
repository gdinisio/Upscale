//
//  ImageUpscaler.swift
//  Upscaler
//
//  Created by Giovanni Di Nisio on 18/12/2025.
//

import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CoreVideo
import Foundation
import Vision
#if canImport(VideoToolbox)
import VideoToolbox
#endif

struct UpscaleComputationResult {
    let image: CGImage
    let backendSummary: String
    let usedAIEnhancement: Bool
    let aiModelSummary: String?
    let aiInferencePassCount: Int
}

enum ImageUpscalerError: LocalizedError {
    case failedToProduceImage
    case failedToCreatePixelBuffer
    case failedToCreateFrame
    case failedToStartProcessingSession
    case unsupportedPixelFormat
    case coreMLOutputNotImage

    var errorDescription: String? {
        switch self {
        case .failedToProduceImage:
            return "Upscaling failed. Please try again with a different scale."
        case .failedToCreatePixelBuffer:
            return "Unable to prepare buffers for super-resolution."
        case .failedToCreateFrame:
            return "Unable to build processing frames for super-resolution."
        case .failedToStartProcessingSession:
            return "Unable to start the super-resolution processor."
        case .unsupportedPixelFormat:
            return "No compatible pixel format was available for super-resolution."
        case .coreMLOutputNotImage:
            return "The AI model did not return an image output."
        }
    }
}

private struct CoreMLModelDescriptor {
    let name: String
    let visionModel: VNCoreMLModel
    let preferredTileSize: CGSize?
    let nominalScale: Double
}

private struct CoreMLPassResult {
    let image: CGImage
    let scaleX: Double
    let scaleY: Double
}

private struct CoreMLPipelineResult {
    let image: CGImage
    let remainingScale: Double
    let modelSummary: String
    let inferencePassCount: Int
}

private struct CoreMLStrategy {
    let restorationModel: CoreMLModelDescriptor?
    let primaryUpscaleModel: CoreMLModelDescriptor
    let secondaryUpscaleModel: CoreMLModelDescriptor?
}

private enum InferenceAugmentation: CaseIterable {
    case identity
    case flipHorizontal
    case flipVertical
    case rotate180
    case rotate90
    case rotate270
    case rotate90FlipH
    case rotate270FlipH
}

struct ImageUpscaler {
    private let videoToolboxTileOverlap = 32

    private let context: CIContext = {
        let options: [CIContextOption: Any] = [
            .useSoftwareRenderer: false
        ]
        return CIContext(options: options)
    }()

    private func coreMLTileOverlap(for qualityMode: UpscaleOptions.AIQualityMode) -> Int {
        switch qualityMode {
        case .fast: return 32
        case .balanced: return 48
        case .ultra: return 64
        }
    }

    // MARK: - High-Precision Intermediate Rendering

    private func createHighPrecisionCGImage(_ ciImage: CIImage, from rect: CGRect) throws -> CGImage {
        guard let cgImage = context.createCGImage(ciImage, from: rect) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return cgImage
    }

    // MARK: - Main Entry Point

    func upscale(_ cgImage: CGImage, options: UpscaleOptions) async throws -> UpscaleComputationResult {
        var currentImage = cgImage
        let requestedScale = max(options.scale, 1.0)
        var remainingScale = requestedScale
        var backends: [String] = []
        var usedAI = false
        var aiModelSummary: String?
        var aiInferencePassCount = 0

        if remainingScale > 1.01 {
            do {
                if let coreMLResult = try await upscaleWithBundledCoreMLModel(
                    currentImage,
                    requestedScale: remainingScale,
                    qualityMode: options.aiQualityMode
                ) {
                    let originalForBrightness = currentImage
                    currentImage = try normalizeBrightness(of: coreMLResult.image, toMatch: originalForBrightness)
                    remainingScale = coreMLResult.remainingScale
                    backends.append("Core ML \(coreMLResult.modelSummary)")
                    aiModelSummary = coreMLResult.modelSummary
                    aiInferencePassCount += coreMLResult.inferencePassCount
                    usedAI = true
                }
            } catch {
                // Keep full app functionality by allowing fallback backends.
            }
        }

        #if canImport(VideoToolbox) && !targetEnvironment(simulator)
        if #available(macOS 26.0, iOS 26.0, *), remainingScale > 1.01 {
            while let factor = bestSuperResolutionFactor(for: remainingScale) {
                do {
                    currentImage = try await upscaleWithSuperResolution(currentImage, scaleFactor: factor)
                    remainingScale /= Double(factor)
                    backends.append("VideoToolbox SR x\(factor)")
                    usedAI = true
                } catch {
                    break
                }

                if remainingScale < 1.01 {
                    break
                }
            }
        }
        #endif

        if remainingScale > 1.01 {
            currentImage = try lanczosUpscale(currentImage, scale: max(remainingScale, 1.0))
            backends.append(String(format: "Lanczos x%.2f", remainingScale))
        }

        let targetWidth = max(1, Int(round(Double(cgImage.width) * requestedScale)))
        let targetHeight = max(1, Int(round(Double(cgImage.height) * requestedScale)))
        if currentImage.width != targetWidth || currentImage.height != targetHeight {
            let normalizeScaleX = Double(targetWidth) / Double(max(currentImage.width, 1))
            let normalizeScaleY = Double(targetHeight) / Double(max(currentImage.height, 1))
            currentImage = try lanczosResample(
                currentImage,
                scaleX: normalizeScaleX,
                scaleY: normalizeScaleY
            )
            backends.append("Normalize to \(targetWidth)x\(targetHeight)")
        }

        if options.applySharpen {
            currentImage = try applyPostProcessing(
                to: currentImage,
                qualityMode: options.aiQualityMode,
                intensity: options.postProcessingIntensity
            )
            backends.append("Post-process")
        }

        if backends.isEmpty {
            backends.append("No processing")
        } else if !usedAI, requestedScale > 1.01 {
            backends.append("No AI model used")
        }

        return UpscaleComputationResult(
            image: currentImage,
            backendSummary: backends.joined(separator: " -> "),
            usedAIEnhancement: usedAI,
            aiModelSummary: aiModelSummary,
            aiInferencePassCount: aiInferencePassCount
        )
    }

    // MARK: - Brightness Normalization

    /// Matches the mean brightness of the upscaled output to the original input,
    /// correcting for any brightness shift introduced by super-resolution models.
    private func normalizeBrightness(of upscaled: CGImage, toMatch original: CGImage) throws -> CGImage {
        let upscaledCI = CIImage(cgImage: upscaled)
        let upscaledExtent = upscaledCI.extent
        let originalCI = CIImage(cgImage: original)

        // Use CIAreaAverage to compute mean color of each image
        let upscaledAvg = upscaledCI.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: upscaledExtent)
        ])
        let originalAvg = originalCI.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: originalCI.extent)
        ])

        // Render 1x1 pixel averages
        var upscaledPixel = [UInt8](repeating: 0, count: 4)
        var originalPixel = [UInt8](repeating: 0, count: 4)
        let onePixel = CGRect(x: 0, y: 0, width: 1, height: 1)

        context.render(upscaledAvg, toBitmap: &upscaledPixel, rowBytes: 4, bounds: onePixel, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        context.render(originalAvg, toBitmap: &originalPixel, rowBytes: 4, bounds: onePixel, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())

        // Compute luminance from mean colors
        let upscaledLum = 0.2126 * Double(upscaledPixel[0]) + 0.7152 * Double(upscaledPixel[1]) + 0.0722 * Double(upscaledPixel[2])
        let originalLum = 0.2126 * Double(originalPixel[0]) + 0.7152 * Double(originalPixel[1]) + 0.0722 * Double(originalPixel[2])

        guard upscaledLum > 2.0, originalLum > 2.0 else {
            return upscaled // Too dark to correct meaningfully
        }

        let ratio = originalLum / upscaledLum

        // Only correct if the shift is meaningful (>2%) but not extreme
        guard abs(ratio - 1.0) > 0.02, ratio > 0.5, ratio < 2.0 else {
            return upscaled
        }

        let corrected = upscaledCI.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(ratio), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: CGFloat(ratio), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(ratio), w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ]).cropped(to: upscaledExtent)

        guard let output = context.createCGImage(corrected, from: upscaledExtent) else {
            return upscaled
        }
        return output
    }

    // MARK: - Lanczos Resampling

    private func lanczosUpscale(_ cgImage: CGImage, scale: Double) throws -> CGImage {
        try lanczosResample(cgImage, scaleX: scale, scaleY: scale)
    }

    private func lanczosResample(_ cgImage: CGImage, scaleX: Double, scaleY: Double) throws -> CGImage {
        guard scaleX > 0, scaleY > 0 else { return cgImage }
        if abs(scaleX - 1.0) < 0.001, abs(scaleY - 1.0) < 0.001 {
            return cgImage
        }

        let input = CIImage(cgImage: cgImage)
        let scaleFilter = CIFilter.lanczosScaleTransform()
        scaleFilter.inputImage = input
        scaleFilter.scale = Float(scaleX)
        scaleFilter.aspectRatio = Float(scaleY / scaleX)

        let output = scaleFilter.outputImage ?? input
        let extent = output.extent.integral
        return try createHighPrecisionCGImage(output, from: extent)
    }

    // MARK: - Multi-Stage Post-Processing

    private func applyPostProcessing(
        to cgImage: CGImage,
        qualityMode: UpscaleOptions.AIQualityMode,
        intensity: Double
    ) throws -> CGImage {
        guard intensity > 0.01 else { return cgImage }
        var current = cgImage

        switch qualityMode {
        case .fast:
            current = try applyUnsharpMask(
                to: current,
                radius: 2.0 * Float(intensity),
                amount: 0.5 * Float(intensity)
            )
        case .balanced:
            current = try applyUnsharpMask(
                to: current,
                radius: 2.5 * Float(intensity),
                amount: 0.6 * Float(intensity)
            )
            current = try applyFinalSharpen(
                to: current,
                sharpness: 0.5 * Float(intensity),
                radius: 1.8
            )
        case .ultra:
            current = try applyUnsharpMask(
                to: current,
                radius: 3.0 * Float(intensity),
                amount: 0.5 * Float(intensity)
            )
            current = try applyLocalContrastEnhancement(to: current, boost: intensity)
            current = try applyFinalSharpen(
                to: current,
                sharpness: 0.5 * Float(intensity),
                radius: 1.8
            )
        }

        return current
    }

    private func applyUnsharpMask(to cgImage: CGImage, radius: Float, amount: Float) throws -> CGImage {
        let input = CIImage(cgImage: cgImage)
        let unsharp = CIFilter.unsharpMask()
        unsharp.inputImage = input
        unsharp.radius = radius
        unsharp.intensity = amount

        let output = unsharp.outputImage ?? input
        let extent = output.extent.integral
        guard let cgOutput = context.createCGImage(output, from: extent) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return cgOutput
    }

    private func applyLocalContrastEnhancement(to cgImage: CGImage, boost: Double) throws -> CGImage {
        let input = CIImage(cgImage: cgImage)
        let extent = input.extent

        let blurred = input.applyingFilter("CIGaussianBlur", parameters: [
            kCIInputRadiusKey: 40.0
        ]).cropped(to: extent)

        let detail = input.applyingFilter("CISubtractBlendMode", parameters: [
            kCIInputBackgroundImageKey: blurred
        ]).cropped(to: extent)

        let boostFactor = CGFloat(1.0 + 0.3 * boost)
        let boostedDetail = detail.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: boostFactor, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: boostFactor, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: boostFactor, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ]).cropped(to: extent)

        let enhanced = boostedDetail.applyingFilter("CIAdditionCompositing", parameters: [
            kCIInputBackgroundImageKey: blurred
        ]).cropped(to: extent)

        guard let output = context.createCGImage(enhanced, from: extent.integral) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return output
    }

    private func applyFinalSharpen(to cgImage: CGImage, sharpness: Float, radius: Float) throws -> CGImage {
        let input = CIImage(cgImage: cgImage)
        let sharpen = CIFilter.sharpenLuminance()
        sharpen.inputImage = input
        sharpen.sharpness = sharpness
        sharpen.radius = radius

        let output = sharpen.outputImage ?? input
        let extent = output.extent.integral
        guard let cgOutput = context.createCGImage(output, from: extent) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return cgOutput
    }

    // MARK: - CoreML Pipeline

    private func upscaleWithBundledCoreMLModel(
        _ cgImage: CGImage,
        requestedScale: Double,
        qualityMode: UpscaleOptions.AIQualityMode
    ) async throws -> CoreMLPipelineResult? {
        guard requestedScale > 1.01 else { return nil }

        let models = try loadBundledCoreMLModels()
        guard !models.isEmpty else { return nil }
        guard let strategy = selectCoreMLStrategy(for: qualityMode, from: models) else { return nil }

        var currentImage = cgImage
        var remainingScale = requestedScale
        var passCount = 0
        var inferencePassCount = 0
        let maxPasses = 4
        let augmentations = augmentations(for: qualityMode)
        var stageLabels: [String] = []

        if let restorationModel = strategy.restorationModel {
            let restorationPass = try runCoreMLPassWithAugmentations(
                on: currentImage,
                model: restorationModel,
                augmentations: augmentations,
                qualityMode: qualityMode
            )
            let restoreTargetWidth = currentImage.width
            let restoreTargetHeight = currentImage.height
            if restorationPass.image.width == restoreTargetWidth && restorationPass.image.height == restoreTargetHeight {
                currentImage = restorationPass.image
            } else {
                currentImage = try lanczosResample(
                    restorationPass.image,
                    scaleX: Double(restoreTargetWidth) / Double(max(restorationPass.image.width, 1)),
                    scaleY: Double(restoreTargetHeight) / Double(max(restorationPass.image.height, 1))
                )
            }
            inferencePassCount += augmentations.count
            stageLabels.append("\(restorationModel.name) restore")
        }

        while remainingScale > 1.01, passCount < maxPasses {
            let primaryPass = try runCoreMLPassWithAugmentations(
                on: currentImage,
                model: strategy.primaryUpscaleModel,
                augmentations: augmentations,
                qualityMode: qualityMode
            )
            inferencePassCount += augmentations.count

            let combinedPass: CoreMLPassResult
            if let secondaryModel = strategy.secondaryUpscaleModel {
                let secondaryPass = try runCoreMLPassWithAugmentations(
                    on: currentImage,
                    model: secondaryModel,
                    augmentations: augmentations,
                    qualityMode: qualityMode
                )
                inferencePassCount += augmentations.count
                combinedPass = try mergeUpscalePassResults(primary: primaryPass, secondary: secondaryPass)
            } else {
                combinedPass = primaryPass
            }

            let effectiveScale = min(combinedPass.scaleX, combinedPass.scaleY)
            guard effectiveScale > 1.01 else { break }

            let normalizedWidth = max(1, Int(round(Double(currentImage.width) * effectiveScale)))
            let normalizedHeight = max(1, Int(round(Double(currentImage.height) * effectiveScale)))

            if combinedPass.image.width != normalizedWidth || combinedPass.image.height != normalizedHeight {
                let correctionScaleX = Double(normalizedWidth) / Double(max(combinedPass.image.width, 1))
                let correctionScaleY = Double(normalizedHeight) / Double(max(combinedPass.image.height, 1))
                currentImage = try lanczosResample(
                    combinedPass.image,
                    scaleX: correctionScaleX,
                    scaleY: correctionScaleY
                )
            } else {
                currentImage = combinedPass.image
            }

            remainingScale /= effectiveScale
            passCount += 1

            let hint = max(strategy.primaryUpscaleModel.nominalScale, 1.0)
            if hint > 1.01, remainingScale < (hint - 0.05) {
                break
            }
        }

        guard passCount > 0 else { return nil }

        stageLabels.append(strategy.primaryUpscaleModel.name)
        if let secondaryModel = strategy.secondaryUpscaleModel {
            stageLabels.append("ensemble \(secondaryModel.name)")
        }

        let summary = "mode \(qualityMode.displayName), pipeline \(stageLabels.joined(separator: " + ")), TTA x\(augmentations.count)"

        return CoreMLPipelineResult(
            image: currentImage,
            remainingScale: remainingScale,
            modelSummary: summary,
            inferencePassCount: inferencePassCount
        )
    }

    // MARK: - CoreML Inference

    private func runCoreMLPass(
        on cgImage: CGImage,
        model: CoreMLModelDescriptor,
        qualityMode: UpscaleOptions.AIQualityMode
    ) throws -> CoreMLPassResult {
        let canRunFullImageDirectly: Bool
        if let fixedInput = model.preferredTileSize {
            canRunFullImageDirectly = Int(fixedInput.width) == cgImage.width && Int(fixedInput.height) == cgImage.height
        } else {
            canRunFullImageDirectly = true
        }

        if canRunFullImageDirectly {
            if let fullOutput = try? runCoreMLModel(model.visionModel, on: cgImage),
               fullOutput.width > cgImage.width,
               fullOutput.height > cgImage.height {
                return CoreMLPassResult(
                    image: fullOutput,
                    scaleX: Double(fullOutput.width) / Double(cgImage.width),
                    scaleY: Double(fullOutput.height) / Double(cgImage.height)
                )
            }
        }

        return try runCoreMLPassWithTiling(on: cgImage, model: model, qualityMode: qualityMode)
    }

    // MARK: - Strategy Selection

    private func selectCoreMLStrategy(
        for qualityMode: UpscaleOptions.AIQualityMode,
        from models: [CoreMLModelDescriptor]
    ) -> CoreMLStrategy? {
        let upscalers = models.filter { $0.nominalScale > 1.01 }
        guard !upscalers.isEmpty else { return nil }

        switch qualityMode {
        case .fast:
            guard let model = preferredFastUpscaleModel(from: upscalers) else { return nil }
            return CoreMLStrategy(restorationModel: nil, primaryUpscaleModel: model, secondaryUpscaleModel: nil)
        case .balanced:
            guard let model = preferredHighQualityUpscaleModel(from: upscalers) else { return nil }
            let restorers = models.filter { $0.nominalScale <= 1.01 && $0.name != model.name }
            let restorationModel = preferredRestorationModel(from: restorers)
            return CoreMLStrategy(restorationModel: restorationModel, primaryUpscaleModel: model, secondaryUpscaleModel: nil)
        case .ultra:
            guard let primary = preferredHighQualityUpscaleModel(from: upscalers) else { return nil }
            let secondary = preferredSecondaryUpscaleModel(primary: primary, from: upscalers)
            let restorers = models.filter { $0.nominalScale <= 1.01 && $0.name != primary.name }
            let restorationModel = preferredRestorationModel(from: restorers)
            return CoreMLStrategy(restorationModel: restorationModel, primaryUpscaleModel: primary, secondaryUpscaleModel: secondary)
        }
    }

    private func preferredFastUpscaleModel(from candidates: [CoreMLModelDescriptor]) -> CoreMLModelDescriptor? {
        let preferredNames = [
            "RealESRGAN",
            "RealESRGAN_x4",
            "RealESRGANx4",
            "RealESRGAN_x2",
            "RealESRGANx2",
            "MMRealSRGAN"
        ]
        return firstMatchingModel(from: candidates, preferredNames: preferredNames)
            ?? candidates.max(by: { $0.nominalScale < $1.nominalScale })
    }

    private func preferredHighQualityUpscaleModel(from candidates: [CoreMLModelDescriptor]) -> CoreMLModelDescriptor? {
        let preferredNames = [
            "MMRealSRGAN",
            "RealESRGAN",
            "RealESRGAN_x4",
            "RealESRGANx4",
            "RealESRGAN_x2",
            "RealESRGANx2"
        ]
        return firstMatchingModel(from: candidates, preferredNames: preferredNames)
            ?? candidates.max(by: { $0.nominalScale < $1.nominalScale })
    }

    private func preferredSecondaryUpscaleModel(
        primary: CoreMLModelDescriptor,
        from candidates: [CoreMLModelDescriptor]
    ) -> CoreMLModelDescriptor? {
        let filtered = candidates.filter { $0.name != primary.name }
        guard !filtered.isEmpty else { return nil }

        let preferredNames = [
            "RealESRGAN",
            "RealESRGAN_x4",
            "RealESRGANx4",
            "MMRealSRGAN"
        ]

        return firstMatchingModel(from: filtered, preferredNames: preferredNames) ?? filtered.first
    }

    private func firstMatchingModel(
        from candidates: [CoreMLModelDescriptor],
        preferredNames: [String]
    ) -> CoreMLModelDescriptor? {
        for preferredName in preferredNames {
            if let exact = candidates.first(where: { $0.name.caseInsensitiveCompare(preferredName) == .orderedSame }) {
                return exact
            }
            if let contains = candidates.first(where: { $0.name.lowercased().contains(preferredName.lowercased()) }) {
                return contains
            }
        }

        return nil
    }

    private func preferredRestorationModel(from candidates: [CoreMLModelDescriptor]) -> CoreMLModelDescriptor? {
        if let bsrgan = candidates.first(where: { $0.name.lowercased().contains("bsrgan") }) {
            return bsrgan
        }
        return candidates.first
    }

    // MARK: - Test-Time Augmentation

    private func augmentations(for qualityMode: UpscaleOptions.AIQualityMode) -> [InferenceAugmentation] {
        switch qualityMode {
        case .fast:
            return [.identity]
        case .balanced:
            return [.identity, .flipHorizontal, .flipVertical, .rotate180]
        case .ultra:
            return InferenceAugmentation.allCases
        }
    }

    private func runCoreMLPassWithAugmentations(
        on cgImage: CGImage,
        model: CoreMLModelDescriptor,
        augmentations: [InferenceAugmentation],
        qualityMode: UpscaleOptions.AIQualityMode
    ) throws -> CoreMLPassResult {
        guard augmentations.count > 1 else {
            return try runCoreMLPass(on: cgImage, model: model, qualityMode: qualityMode)
        }

        var outputs: [CGImage] = []
        var scalesX: [Double] = []
        var scalesY: [Double] = []

        let inputWidth = cgImage.width
        let inputHeight = cgImage.height

        for augmentation in augmentations {
            let transformedInput = try applyAugmentation(augmentation, to: cgImage)
            let pass = try runCoreMLPass(on: transformedInput, model: model, qualityMode: qualityMode)
            let restoredOutput = try applyInverseAugmentation(augmentation, to: pass.image)

            outputs.append(restoredOutput)
            scalesX.append(Double(restoredOutput.width) / Double(max(inputWidth, 1)))
            scalesY.append(Double(restoredOutput.height) / Double(max(inputHeight, 1)))
        }

        let merged = try mergeAugmentedOutputs(outputs)
        let averageScaleX = scalesX.reduce(0, +) / Double(max(scalesX.count, 1))
        let averageScaleY = scalesY.reduce(0, +) / Double(max(scalesY.count, 1))

        return CoreMLPassResult(image: merged, scaleX: averageScaleX, scaleY: averageScaleY)
    }

    // MARK: - Ensemble Blending

    private func mergeUpscalePassResults(
        primary: CoreMLPassResult,
        secondary: CoreMLPassResult
    ) throws -> CoreMLPassResult {
        let targetWidth = max(primary.image.width, secondary.image.width)
        let targetHeight = max(primary.image.height, secondary.image.height)

        let primaryAligned: CGImage
        if primary.image.width == targetWidth, primary.image.height == targetHeight {
            primaryAligned = primary.image
        } else {
            primaryAligned = try lanczosResample(
                primary.image,
                scaleX: Double(targetWidth) / Double(max(primary.image.width, 1)),
                scaleY: Double(targetHeight) / Double(max(primary.image.height, 1))
            )
        }

        let secondaryAligned: CGImage
        if secondary.image.width == targetWidth, secondary.image.height == targetHeight {
            secondaryAligned = secondary.image
        } else {
            secondaryAligned = try lanczosResample(
                secondary.image,
                scaleX: Double(targetWidth) / Double(max(secondary.image.width, 1)),
                scaleY: Double(targetHeight) / Double(max(secondary.image.height, 1))
            )
        }

        let blended = try detailAwareBlend(primary: primaryAligned, secondary: secondaryAligned)
        let mergedScaleX = (primary.scaleX + secondary.scaleX) / 2.0
        let mergedScaleY = (primary.scaleY + secondary.scaleY) / 2.0

        return CoreMLPassResult(image: blended, scaleX: mergedScaleX, scaleY: mergedScaleY)
    }

    private func detailAwareBlend(primary: CGImage, secondary: CGImage) throws -> CGImage {
        let primaryImage = CIImage(cgImage: primary)
        let secondaryImage = CIImage(cgImage: secondary)
        let extent = CGRect(x: 0, y: 0, width: primary.width, height: primary.height)

        let edgeMask = primaryImage
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 1.25
            ])
            .applyingFilter("CIEdges", parameters: [
                kCIInputIntensityKey: 2.4
            ])
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 0.0,
                kCIInputContrastKey: 1.3
            ])
            .applyingFilter("CIGaussianBlur", parameters: [
                kCIInputRadiusKey: 1.4
            ])
            .cropped(to: extent)

        let blend = CIFilter.blendWithMask()
        blend.inputImage = primaryImage
        blend.backgroundImage = secondaryImage
        blend.maskImage = edgeMask

        let mixed = blend.outputImage ?? primaryImage

        let stabilize = CIFilter.dissolveTransition()
        stabilize.inputImage = mixed
        stabilize.targetImage = secondaryImage
        stabilize.time = 0.18

        let outputImage = (stabilize.outputImage ?? mixed).cropped(to: extent)
        guard let output = context.createCGImage(outputImage, from: extent) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return output
    }

    // MARK: - Augmentation Transforms

    private func applyAugmentation(_ augmentation: InferenceAugmentation, to cgImage: CGImage) throws -> CGImage {
        guard augmentation != .identity else { return cgImage }

        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let input = CIImage(cgImage: cgImage)

        let transformed: CIImage
        let outputExtent: CGRect

        switch augmentation {
        case .identity:
            return cgImage
        case .flipHorizontal:
            let t = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
            transformed = input.transformed(by: t)
            outputExtent = CGRect(x: 0, y: 0, width: width, height: height)
        case .flipVertical:
            let t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
            transformed = input.transformed(by: t)
            outputExtent = CGRect(x: 0, y: 0, width: width, height: height)
        case .rotate180:
            let t = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
            transformed = input.transformed(by: t)
            outputExtent = CGRect(x: 0, y: 0, width: width, height: height)
        case .rotate90:
            let t = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
            transformed = input.transformed(by: t)
            outputExtent = CGRect(x: 0, y: 0, width: height, height: width)
        case .rotate270:
            let t = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
            transformed = input.transformed(by: t)
            outputExtent = CGRect(x: 0, y: 0, width: height, height: width)
        case .rotate90FlipH:
            let rotate = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
            let flip = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: height, ty: 0)
            transformed = input.transformed(by: rotate).transformed(by: flip)
            outputExtent = CGRect(x: 0, y: 0, width: height, height: width)
        case .rotate270FlipH:
            let rotate = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
            let flip = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: height, ty: 0)
            transformed = input.transformed(by: rotate).transformed(by: flip)
            outputExtent = CGRect(x: 0, y: 0, width: height, height: width)
        }

        let cropped = transformed.cropped(to: outputExtent)
        return try createHighPrecisionCGImage(cropped, from: outputExtent)
    }

    private func applyInverseAugmentation(_ augmentation: InferenceAugmentation, to cgImage: CGImage) throws -> CGImage {
        switch augmentation {
        case .identity:
            return cgImage
        case .flipHorizontal:
            return try applyAugmentation(.flipHorizontal, to: cgImage)
        case .flipVertical:
            return try applyAugmentation(.flipVertical, to: cgImage)
        case .rotate180:
            return try applyAugmentation(.rotate180, to: cgImage)
        case .rotate90:
            return try applyAugmentation(.rotate270, to: cgImage)
        case .rotate270:
            return try applyAugmentation(.rotate90, to: cgImage)
        case .rotate90FlipH:
            return try applyAugmentation(.rotate90FlipH, to: cgImage)
        case .rotate270FlipH:
            return try applyAugmentation(.rotate270FlipH, to: cgImage)
        }
    }

    // MARK: - TTA Merge (True Pixel Average)

    private func mergeAugmentedOutputs(_ images: [CGImage]) throws -> CGImage {
        guard let first = images.first else {
            throw ImageUpscalerError.failedToProduceImage
        }
        if images.count == 1 {
            return first
        }

        let targetWidth = first.width
        let targetHeight = first.height
        let extent = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        var merged = CIImage(cgImage: first)

        for (index, image) in images.enumerated().dropFirst() {
            let aligned: CGImage
            if image.width == targetWidth, image.height == targetHeight {
                aligned = image
            } else {
                aligned = try lanczosResample(
                    image,
                    scaleX: Double(targetWidth) / Double(max(image.width, 1)),
                    scaleY: Double(targetHeight) / Double(max(image.height, 1))
                )
            }

            let blendFactor = Float(1.0 / Double(index + 1))
            let dissolve = CIFilter.dissolveTransition()
            dissolve.inputImage = CIImage(cgImage: aligned)
            dissolve.targetImage = merged
            dissolve.time = blendFactor
            merged = dissolve.outputImage ?? merged
        }

        guard let output = context.createCGImage(merged, from: extent) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return output
    }

    // MARK: - Gradient-Blended Tile Stitching

    private func runCoreMLPassWithTiling(
        on cgImage: CGImage,
        model: CoreMLModelDescriptor,
        qualityMode: UpscaleOptions.AIQualityMode
    ) throws -> CoreMLPassResult {
        let preferredTileWidth = Int(model.preferredTileSize?.width ?? 768)
        let preferredTileHeight = Int(model.preferredTileSize?.height ?? 768)
        let hasFixedInputSize = model.preferredTileSize != nil
        let tileWidth = hasFixedInputSize
            ? max(64, preferredTileWidth)
            : min(cgImage.width, max(64, preferredTileWidth))
        let tileHeight = hasFixedInputSize
            ? max(64, preferredTileHeight)
            : min(cgImage.height, max(64, preferredTileHeight))
        let workingWidth = max(cgImage.width, tileWidth)
        let workingHeight = max(cgImage.height, tileHeight)
        let sourceRect = CGRect(x: 0, y: 0, width: workingWidth, height: workingHeight)

        let source: CIImage = {
            let base = CIImage(cgImage: cgImage)
            if workingWidth == cgImage.width && workingHeight == cgImage.height {
                return base
            }
            return base.clampedToExtent().cropped(to: sourceRect)
        }()

        let overlap = min(coreMLTileOverlap(for: qualityMode), max(0, min(tileWidth, tileHeight) / 4))
        let stepX = max(1, tileWidth - overlap)
        let stepY = max(1, tileHeight - overlap)

        let xOrigins = tileOrigins(total: workingWidth, tile: tileWidth, step: stepX)
        let yOrigins = tileOrigins(total: workingHeight, tile: tileHeight, step: stepY)

        var inferredScaleX: Double?
        var inferredScaleY: Double?
        var outputRect = CGRect.zero
        var stitchedImage: CIImage?

        for y in yOrigins {
            for x in xOrigins {
                let tileSourceRect = CGRect(
                    x: x,
                    y: y,
                    width: min(tileWidth, workingWidth - x),
                    height: min(tileHeight, workingHeight - y)
                )

                guard let tileCG = context.createCGImage(source, from: tileSourceRect) else {
                    throw ImageUpscalerError.failedToProduceImage
                }

                let tileOutput = try runCoreMLModel(model.visionModel, on: tileCG)

                let tileScaleX = Double(tileOutput.width) / Double(max(tileCG.width, 1))
                let tileScaleY = Double(tileOutput.height) / Double(max(tileCG.height, 1))

                if inferredScaleX == nil || inferredScaleY == nil {
                    inferredScaleX = tileScaleX
                    inferredScaleY = tileScaleY
                    outputRect = CGRect(
                        x: 0,
                        y: 0,
                        width: Double(workingWidth) * tileScaleX,
                        height: Double(workingHeight) * tileScaleY
                    )
                    stitchedImage = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: outputRect)
                }

                guard let scaleX = inferredScaleX,
                      let scaleY = inferredScaleY,
                      let currentStitched = stitchedImage else {
                    throw ImageUpscalerError.failedToProduceImage
                }

                let isLeftEdge = x == 0
                let isBottomEdge = y == 0
                let isRightEdge = (x + Int(tileSourceRect.width)) >= workingWidth
                let isTopEdge = (y + Int(tileSourceRect.height)) >= workingHeight

                let overlapLeft = isLeftEdge ? 0 : overlap
                let overlapBottom = isBottomEdge ? 0 : overlap
                let overlapRight = isRightEdge ? 0 : overlap
                let overlapTop = isTopEdge ? 0 : overlap

                let outputTileWidth = tileOutput.width
                let outputTileHeight = tileOutput.height

                let tileCI = CIImage(cgImage: tileOutput)

                let placeX = Double(x) * scaleX
                let placeY = Double(y) * scaleY

                let positionedTile = tileCI.transformed(
                    by: CGAffineTransform(translationX: placeX, y: placeY)
                )

                let mask = gradientAlphaMask(
                    tileWidth: outputTileWidth,
                    tileHeight: outputTileHeight,
                    overlapLeft: Int(Double(overlapLeft) * scaleX),
                    overlapRight: Int(Double(overlapRight) * scaleX),
                    overlapBottom: Int(Double(overlapBottom) * scaleY),
                    overlapTop: Int(Double(overlapTop) * scaleY)
                )
                let positionedMask = mask.transformed(
                    by: CGAffineTransform(translationX: placeX, y: placeY)
                )

                let blendFilter = CIFilter.blendWithMask()
                blendFilter.inputImage = positionedTile
                blendFilter.backgroundImage = currentStitched
                blendFilter.maskImage = positionedMask

                stitchedImage = (blendFilter.outputImage ?? positionedTile.composited(over: currentStitched))
                    .cropped(to: outputRect)
            }
        }

        guard let finalImage = stitchedImage,
              let scaleX = inferredScaleX,
              let scaleY = inferredScaleY,
              var output = context.createCGImage(finalImage, from: outputRect) else {
            throw ImageUpscalerError.failedToProduceImage
        }

        if workingWidth != cgImage.width || workingHeight != cgImage.height {
            let targetRect = CGRect(
                x: 0,
                y: 0,
                width: Double(cgImage.width) * scaleX,
                height: Double(cgImage.height) * scaleY
            ).integral

            guard let cropped = context.createCGImage(CIImage(cgImage: output), from: targetRect) else {
                throw ImageUpscalerError.failedToProduceImage
            }
            output = cropped
        }

        return CoreMLPassResult(image: output, scaleX: scaleX, scaleY: scaleY)
    }

    private func gradientAlphaMask(
        tileWidth: Int,
        tileHeight: Int,
        overlapLeft: Int,
        overlapRight: Int,
        overlapBottom: Int,
        overlapTop: Int
    ) -> CIImage {
        let extent = CGRect(x: 0, y: 0, width: tileWidth, height: tileHeight)
        var mask = CIImage(color: .white).cropped(to: extent)

        if overlapLeft > 0 {
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: 0, y: 0)
            gradient.point1 = CGPoint(x: overlapLeft, y: 0)
            gradient.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            gradient.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            if let g = gradient.outputImage?.cropped(to: extent) {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: g
                ])
            }
        }

        if overlapRight > 0 {
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: tileWidth - overlapRight, y: 0)
            gradient.point1 = CGPoint(x: tileWidth, y: 0)
            gradient.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            gradient.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            if let g = gradient.outputImage?.cropped(to: extent) {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: g
                ])
            }
        }

        if overlapBottom > 0 {
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: 0, y: 0)
            gradient.point1 = CGPoint(x: 0, y: overlapBottom)
            gradient.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            gradient.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            if let g = gradient.outputImage?.cropped(to: extent) {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: g
                ])
            }
        }

        if overlapTop > 0 {
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: 0, y: tileHeight - overlapTop)
            gradient.point1 = CGPoint(x: 0, y: tileHeight)
            gradient.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            gradient.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            if let g = gradient.outputImage?.cropped(to: extent) {
                mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: g
                ])
            }
        }

        return mask.cropped(to: extent)
    }

    // MARK: - CoreML Model Execution

    private func runCoreMLModel(_ model: VNCoreMLModel, on cgImage: CGImage) throws -> CGImage {
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        guard let results = request.results else {
            throw ImageUpscalerError.failedToProduceImage
        }

        if let pixelObservation = results.compactMap({ $0 as? VNPixelBufferObservation }).first {
            return try cgImageFromPixelBuffer(pixelObservation.pixelBuffer)
        }

        if let featureObservation = results.compactMap({ $0 as? VNCoreMLFeatureValueObservation }).first,
           let imageBuffer = featureObservation.featureValue.imageBufferValue {
            return try cgImageFromPixelBuffer(imageBuffer)
        }

        throw ImageUpscalerError.coreMLOutputNotImage
    }

    private func cgImageFromPixelBuffer(_ pixelBuffer: CVPixelBuffer) throws -> CGImage {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(
            x: 0,
            y: 0,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        return try createHighPrecisionCGImage(image, from: rect)
    }

    // MARK: - Model Loading

    private func loadBundledCoreMLModels() throws -> [CoreMLModelDescriptor] {
        var descriptors: [CoreMLModelDescriptor] = []

        for modelURL in coreMLModelURLs() {
            do {
                let model = try MLModel(contentsOf: modelURL)
                let inputDescriptions = model.modelDescription.inputDescriptionsByName
                let outputDescriptions = model.modelDescription.outputDescriptionsByName

                guard let inputDescription = inputDescriptions.values.first(where: { $0.type == .image }),
                      let outputDescription = outputDescriptions.values.first(where: { $0.type == .image }) else {
                    continue
                }

                let visionModel = try VNCoreMLModel(for: model)
                let modelName = modelURL.deletingPathExtension().lastPathComponent
                let tileSize = preferredTileSize(from: inputDescription.imageConstraint)
                let nominalScale = nominalScale(
                    inputConstraint: inputDescription.imageConstraint,
                    outputConstraint: outputDescription.imageConstraint,
                    modelName: modelName
                )

                descriptors.append(
                    CoreMLModelDescriptor(
                        name: modelName,
                        visionModel: visionModel,
                        preferredTileSize: tileSize,
                        nominalScale: nominalScale
                    )
                )
            } catch {
                continue
            }
        }

        return descriptors
    }

    private func preferredTileSize(from constraint: MLImageConstraint?) -> CGSize? {
        guard let constraint,
              constraint.pixelsWide > 0,
              constraint.pixelsHigh > 0 else {
            return nil
        }

        return CGSize(width: constraint.pixelsWide, height: constraint.pixelsHigh)
    }

    private func coreMLModelURLs() -> [URL] {
        let preferredModelNames = [
            "MMRealSRGAN",
            "MMRealSRNet",
            "RealESRGAN",
            "RealESRGAN_x4",
            "RealESRGANx4",
            "RealESRGAN_x2",
            "RealESRGANx2",
            "BSRGAN",
            "bsrgan",
            "SwinIR_x2",
            "BSRGAN_x2",
            "SuperResolution_x2"
        ]

        var urls: [URL] = []
        for modelName in preferredModelNames {
            if let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc") {
                urls.append(url)
            }
        }

        for directory in [nil, "Models"] {
            if let discovered = Bundle.main.urls(forResourcesWithExtension: "mlmodelc", subdirectory: directory) {
                for url in discovered where !urls.contains(url) {
                    urls.append(url)
                }
            }
        }

        return urls
    }

    private func nominalScale(
        inputConstraint: MLImageConstraint?,
        outputConstraint: MLImageConstraint?,
        modelName: String
    ) -> Double {
        if let inputConstraint,
           let outputConstraint,
           inputConstraint.pixelsWide > 0,
           inputConstraint.pixelsHigh > 0,
           outputConstraint.pixelsWide > 0,
           outputConstraint.pixelsHigh > 0 {
            let scaleX = Double(outputConstraint.pixelsWide) / Double(inputConstraint.pixelsWide)
            let scaleY = Double(outputConstraint.pixelsHigh) / Double(inputConstraint.pixelsHigh)
            let normalized = min(scaleX, scaleY)
            if normalized.isFinite, normalized > 0 {
                return normalized
            }
        }

        return scaleHint(from: modelName) ?? 1.0
    }

    private func scaleHint(from modelName: String) -> Double? {
        let normalized = modelName.lowercased()
        if normalized.contains("mmrealsrgan") {
            return 4.0
        }
        if normalized.contains("x4") || normalized.contains("4x") {
            return 4.0
        }
        if normalized.contains("realesrgan") {
            return 4.0
        }
        if normalized.contains("x3") || normalized.contains("3x") {
            return 3.0
        }
        if normalized.contains("x2") || normalized.contains("2x") {
            return 2.0
        }
        if normalized.contains("bsrgan") {
            return 1.0
        }
        return nil
    }

    private func tileOrigins(total: Int, tile: Int, step: Int) -> [Int] {
        guard total > tile else { return [0] }

        var origins: [Int] = []
        var current = 0
        while current < (total - tile) {
            origins.append(current)
            current += step
        }

        let finalOrigin = max(0, total - tile)
        if origins.last != finalOrigin {
            origins.append(finalOrigin)
        }

        return origins
    }

    // MARK: - VideoToolbox Super Resolution

    #if canImport(VideoToolbox) && !targetEnvironment(simulator)
    @available(macOS 26.0, iOS 26.0, *)
    private func bestSuperResolutionFactor(for scale: Double) -> Int? {
        guard VTSuperResolutionScalerConfiguration.isSupported else { return nil }

        let supportedFactors = VTSuperResolutionScalerConfiguration.supportedScaleFactors
            .compactMap(resolveScaleFactor)
            .filter { $0 > 1 }
            .sorted(by: >)

        return supportedFactors.first { Double($0) <= scale + 0.001 }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func upscaleWithSuperResolution(_ cgImage: CGImage, scaleFactor: Int) async throws -> CGImage {
        if requiresSuperResolutionTiling(for: cgImage) {
            return try await upscaleWithSuperResolutionTiling(cgImage, scaleFactor: scaleFactor)
        }
        return try await upscaleSingleFrameWithSuperResolution(cgImage, scaleFactor: scaleFactor)
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func upscaleSingleFrameWithSuperResolution(_ cgImage: CGImage, scaleFactor: Int) async throws -> CGImage {
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: cgImage.width,
            frameHeight: cgImage.height,
            scaleFactor: scaleFactor,
            inputType: .image,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        ) else {
            throw ImageUpscalerError.failedToProduceImage
        }

        if configuration.configurationModelStatus != .ready {
            try await configuration.downloadConfigurationModel()
        }

        guard configuration.configurationModelStatus == .ready else {
            throw ImageUpscalerError.failedToProduceImage
        }

        let pixelFormat = try preferredPixelFormat(from: configuration.supportedPixelFormats)
        let sourceBuffer = try makePixelBuffer(
            width: cgImage.width,
            height: cgImage.height,
            pixelFormat: pixelFormat,
            baseAttributes: configuration.sourcePixelBufferAttributes
        )

        let destinationBuffer = try makePixelBuffer(
            width: cgImage.width * scaleFactor,
            height: cgImage.height * scaleFactor,
            pixelFormat: pixelFormat,
            baseAttributes: configuration.destinationPixelBufferAttributes
        )

        let colorSpace = cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        context.render(
            CIImage(cgImage: cgImage),
            to: sourceBuffer,
            bounds: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height),
            colorSpace: colorSpace
        )

        guard let sourceFrame = VTFrameProcessorFrame(buffer: sourceBuffer, presentationTimeStamp: .zero),
              let destinationFrame = VTFrameProcessorFrame(buffer: destinationBuffer, presentationTimeStamp: .zero),
              let parameters = VTSuperResolutionScalerParameters(
                sourceFrame: sourceFrame,
                previousFrame: nil,
                previousOutputFrame: nil,
                opticalFlow: nil,
                submissionMode: .random,
                destinationFrame: destinationFrame
              ) else {
            throw ImageUpscalerError.failedToCreateFrame
        }

        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            throw ImageUpscalerError.failedToStartProcessingSession
        }
        defer { processor.endSession() }

        let processed = try await processor.process(parameters: parameters)
        guard let outputFrame = processed.destinationFrame else {
            throw ImageUpscalerError.failedToProduceImage
        }

        return try cgImageFromPixelBuffer(outputFrame.buffer)
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func upscaleWithSuperResolutionTiling(_ cgImage: CGImage, scaleFactor: Int) async throws -> CGImage {
        let source = CIImage(cgImage: cgImage)
        let outputWidth = cgImage.width * scaleFactor
        let outputHeight = cgImage.height * scaleFactor

        let outputRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        var stitched = CIImage(color: .clear).cropped(to: outputRect)

        let maxTileWidth = superResolutionMaxInputWidth
        let maxTileHeight = superResolutionMaxInputHeight
        let stepX = max(1, maxTileWidth - videoToolboxTileOverlap)
        let stepY = max(1, maxTileHeight - videoToolboxTileOverlap)

        var y = 0
        while y < cgImage.height {
            var x = 0
            while x < cgImage.width {
                let tileWidth = min(maxTileWidth, cgImage.width - x)
                let tileHeight = min(maxTileHeight, cgImage.height - y)
                let tileSourceRect = CGRect(x: x, y: y, width: tileWidth, height: tileHeight)

                guard let tileCG = context.createCGImage(source, from: tileSourceRect) else {
                    throw ImageUpscalerError.failedToProduceImage
                }

                let tileUpscaled = try await upscaleSingleFrameWithSuperResolution(tileCG, scaleFactor: scaleFactor)

                let trimLeft = x == 0 ? 0 : videoToolboxTileOverlap / 2
                let trimBottom = y == 0 ? 0 : videoToolboxTileOverlap / 2
                let trimRight = (x + tileWidth) >= cgImage.width ? 0 : videoToolboxTileOverlap / 2
                let trimTop = (y + tileHeight) >= cgImage.height ? 0 : videoToolboxTileOverlap / 2

                let trimmedSourceRect = CGRect(
                    x: trimLeft * scaleFactor,
                    y: trimBottom * scaleFactor,
                    width: max(1, tileUpscaled.width - (trimLeft + trimRight) * scaleFactor),
                    height: max(1, tileUpscaled.height - (trimBottom + trimTop) * scaleFactor)
                )

                let placedRect = CGRect(
                    x: CGFloat((x + trimLeft) * scaleFactor),
                    y: CGFloat((y + trimBottom) * scaleFactor),
                    width: trimmedSourceRect.width,
                    height: trimmedSourceRect.height
                )

                let trimmedTile = CIImage(cgImage: tileUpscaled)
                    .cropped(to: trimmedSourceRect)
                    .transformed(
                        by: CGAffineTransform(
                            translationX: placedRect.origin.x - trimmedSourceRect.origin.x,
                            y: placedRect.origin.y - trimmedSourceRect.origin.y
                        )
                    )

                stitched = trimmedTile.composited(over: stitched)
                x += stepX
            }
            y += stepY
        }

        guard let output = context.createCGImage(stitched, from: outputRect) else {
            throw ImageUpscalerError.failedToProduceImage
        }
        return output
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func preferredPixelFormat(from formats: [OSType]) throws -> OSType {
        let preferred: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_32ARGB
        ]

        if let selected = preferred.first(where: { formats.contains($0) }) {
            return selected
        }
        if let fallback = formats.first {
            return fallback
        }
        throw ImageUpscalerError.unsupportedPixelFormat
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func resolveScaleFactor(_ factor: Any) -> Int? {
        if let intValue = factor as? Int {
            return intValue
        }
        if let number = factor as? NSNumber {
            return number.intValue
        }
        return nil
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func requiresSuperResolutionTiling(for image: CGImage) -> Bool {
        image.width > superResolutionMaxInputWidth || image.height > superResolutionMaxInputHeight
    }

    private var superResolutionMaxInputWidth: Int {
        1920
    }

    private var superResolutionMaxInputHeight: Int {
        #if os(iOS)
        1080
        #else
        1920
        #endif
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func makePixelBuffer(
        width: Int,
        height: Int,
        pixelFormat: OSType,
        baseAttributes: [String: Any]
    ) throws -> CVPixelBuffer {
        var attributes = baseAttributes
        attributes[kCVPixelBufferPixelFormatTypeKey as String] = pixelFormat
        attributes[kCVPixelBufferWidthKey as String] = width
        attributes[kCVPixelBufferHeightKey as String] = height
        attributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        attributes[kCVPixelBufferCGImageCompatibilityKey as String] = true
        attributes[kCVPixelBufferCGBitmapContextCompatibilityKey as String] = true

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil,
            width,
            height,
            pixelFormat,
            attributes as CFDictionary,
            &pixelBuffer
        )

        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw ImageUpscalerError.failedToCreatePixelBuffer
        }
        return pixelBuffer
    }
    #endif
}
