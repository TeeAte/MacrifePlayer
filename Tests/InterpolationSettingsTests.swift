import Foundation

@main
enum InterpolationSettingsTests {
    static func main() {
        testIndependentInputProfiles()
        withDefaults { defaults in
            let file = PlaybackSettings(defaults: defaults)
            let capture = PlaybackSettings(defaults: defaults, inputKind: .captureCard)
            precondition(capture.interpolationBackend == .odfVFI && capture.interpolationFlowResolution == .p384)
            capture.interpolationFlowResolution = .p480
            capture.resetRIFEToDefaults()
            precondition(capture.interpolationBackend == .odfVFI && capture.interpolationFlowResolution == .p384)
            file.interpolationBackend = .vtOpticalFlow
            precondition(file.interpolationFlowResolution == .p384)
            precondition(file.availableFlowResolutions == FlowInferenceResolution.allCases)
            precondition(file.availableComputePrecisions.isEmpty)
            file.interpolationFlowResolution = .p192
            capture.interpolationBackend = .vtOpticalFlow
            capture.interpolationFlowResolution = .p384
            file.interpolationBackend = .appleVideoToolbox
            file.interpolationFlowResolution = .p720
            file.interpolationBackend = .vtOpticalFlow
            precondition(file.interpolationFlowResolution == .p192)
            precondition(PlaybackSettings(defaults: defaults,inputKind: .captureCard).interpolationFlowResolution == .p384)
            file.resetRIFEToDefaults()
            file.interpolationBackend = .vtOpticalFlow
            precondition(file.interpolationFlowResolution == .p384)
            precondition(capture.interpolationFlowResolution == .p384)
        }
        withDefaults { defaults in
            let file = PlaybackSettings(defaults: defaults)
            file.interpolationBackend = .odfVFI
            precondition(file.interpolationFlowResolution == .p256)
            precondition(file.availableFlowResolutions.contains(.p192))
            precondition(file.availableComputePrecisions.isEmpty)
            precondition(file.computePrecisionDescription.contains("FP16"))
            file.interpolationFlowResolution = .p192
            file.interpolationBackend = .rifeMetalFast
            file.interpolationFlowResolution = .p384
            file.interpolationBackend = .odfVFI
            precondition(file.interpolationFlowResolution == .p192)
            let capture = PlaybackSettings(defaults: defaults, inputKind: .captureCard)
            capture.interpolationBackend = .odfVFI
            capture.interpolationFlowResolution = .p320
            precondition(file.interpolationFlowResolution == .p192)
            precondition(PlaybackSettings(defaults: defaults,inputKind: .captureCard).interpolationFlowResolution == .p320)
        }

        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            settings.interpolationBackend = .rifeMetalFast
            for tier in [FlowInferenceResolution.p192,.p256,.p320,.p384,.p480] {
                precondition(settings.availableFlowResolutions.contains(tier))
                settings.interpolationFlowResolution = tier
                precondition(PlaybackSettings(defaults: defaults).interpolationFlowResolution == tier)
                precondition(RIFEModelChoice.v426.compiledVariant(resolution: tier) == "rife_426_fp16_\(tier.height)p_blocks")
                precondition(RIFEModelChoice.heavy426.compiledVariant(resolution: tier) == nil)
            }
            settings.interpolationBackend = .rifeCoreML
            precondition(settings.availableFlowResolutions.contains(.p192))
            settings.interpolationFlowResolution = .p192
            precondition(settings.interpolationFlowResolution == .p192)
            settings.rifeModel = .heavy426
            precondition(!settings.availableFlowResolutions.contains(.p192))
            settings.interpolationBackend = .appleVideoToolbox
            precondition(!settings.availableFlowResolutions.contains(.p256))
        }
        withDefaults { defaults in
            defaults.set("appleLowLatency", forKey: PlaybackSettings.Key.rifeModel.rawValue)
            defaults.set("extreme", forKey: PlaybackSettings.Key.captureLowLatencyMode.rawValue)
            let settings = PlaybackSettings(defaults: defaults)
            precondition(settings.interpolationBackend == .appleVideoToolbox)
            precondition(settings.rifeModel == .v426)
            precondition(settings.interpolationFlowResolution == .p720)
            precondition(settings.captureLowLatencyMode == .extreme)
            precondition(settings.availableComputePrecisions.isEmpty)
        }
        withDefaults { defaults in
            defaults.set("heavy426", forKey: PlaybackSettings.Key.rifeModel.rawValue)
            defaults.set("fp32", forKey: PlaybackSettings.Key.rifePrecision.rawValue)
            let settings = PlaybackSettings(defaults: defaults)
            precondition(settings.interpolationBackend == .rifeCoreML && settings.rifeModel == .heavy426)
            precondition(settings.interpolationFlowResolution == .p576)
            precondition(settings.rifePrecision == .fp16, "Do not claim that an old, ineffective FP32 toggle selected FP32 weights")
        }
        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            settings.interpolationFlowResolution = .p1080
            settings.rifeModel = .heavy426
            precondition(settings.interpolationFlowResolution == .p576)
            settings.interpolationFlowResolution = .p720
            settings.interpolationBackend = .appleVideoToolbox
            precondition(settings.interpolationFlowResolution == .p720)
            settings.interpolationFlowResolution = .p1440
            settings.interpolationBackend = .rifeCoreML
            precondition(settings.interpolationFlowResolution == .p720)
            settings.rifeModel = .v426
            precondition(settings.interpolationFlowResolution == .p1080)
            let reopened = PlaybackSettings(defaults: defaults)
            precondition(reopened.interpolationFlowResolution == .p1080)
            reopened.interpolationBackend = .appleVideoToolbox
            precondition(reopened.interpolationFlowResolution == .p1440)
        }
        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            settings.interpolationBackend = .appleVideoToolbox
            settings.interpolationFlowResolution = .p1080
            settings.captureLowLatencyMode = .extreme
            settings.rifeModel = .heavy426
            precondition(settings.interpolationBackend == .appleVideoToolbox)
            precondition(settings.interpolationFlowResolution == .p1080)
            settings.interpolationBackend = .rifeCoreML
            precondition(settings.captureLowLatencyMode == .extreme && settings.rifeModel == .heavy426)
            settings.captureLowLatencyMode = .off
            precondition(settings.captureLowLatencyMode == .balanced)
            precondition(!CaptureLowLatencyMode.allCases.contains(.off), "Do not offer a duplicate file-buffering mode for live capture")
            precondition(settings.rifeModel == .heavy426 && settings.interpolationFlowResolution == .p576)
        }
        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            precondition(settings.availableComputePrecisions == [.fp16])
            precondition(settings.availableComputePrecisions.count <= 1, "Hide a numeric-precision selector that cannot change anything")
            settings.rifePrecision = .fp32
            precondition(settings.rifePrecision == .fp16)
            settings.rifeModel = .heavy426
            settings.interpolationFlowResolution = .p720
            settings.interpolationFlowResolution = .p1440
            precondition(settings.interpolationFlowResolution == .p720)
            precondition(!settings.availableFlowResolutions.contains(.p1440))
            settings.resetRIFEToDefaults()
            precondition(settings.interpolationBackend == .rifeCoreML && settings.rifeModel == .v426)
            precondition(settings.interpolationFlowResolution == .p576 && settings.captureLowLatencyMode == .balanced)
            settings.rifeModel = .heavy426
            precondition(settings.interpolationFlowResolution == .p576)
        }
        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            settings.interpolationBackend = .metalFX
            precondition(settings.interpolationFlowResolution == .p720)
            settings.interpolationFlowResolution = .p1080
            precondition(settings.availableComputePrecisions.isEmpty)
            precondition(settings.computePrecisionDescription.contains("系统管理"))
            settings.interpolationBackend = .appleVideoToolbox
            settings.interpolationFlowResolution = .p576
            settings.interpolationBackend = .rifeCoreML
            settings.interpolationFlowResolution = .p1440
            let reopened = PlaybackSettings(defaults: defaults)
            reopened.interpolationBackend = .metalFX
            precondition(reopened.interpolationFlowResolution == .p1080)
            reopened.resetRIFEToDefaults()
            reopened.interpolationBackend = .metalFX
            precondition(reopened.interpolationFlowResolution == .p720)
        }
        withDefaults { defaults in
            let settings = PlaybackSettings(defaults: defaults)
            settings.interpolationFlowResolution = .p576
            settings.interpolationBackend = .rifeMetalFast
            precondition(settings.interpolationFlowResolution == .p1080)
            precondition(settings.availableComputePrecisions.isEmpty)
            precondition(settings.computePrecisionDescription.contains("FP16"))
            settings.interpolationFlowResolution = .p720
            settings.captureLowLatencyMode = .extreme
            settings.interpolationBackend = .appleVideoToolbox
            precondition(settings.interpolationFlowResolution == .p720)
            settings.interpolationFlowResolution = .p1440
            let reopened = PlaybackSettings(defaults: defaults)
            reopened.interpolationBackend = .rifeMetalFast
            precondition(reopened.interpolationFlowResolution == .p720)
            precondition(reopened.captureLowLatencyMode == .extreme)
            reopened.interpolationBackend = .rifeCoreML
            precondition(reopened.interpolationFlowResolution == .p576)
            reopened.resetRIFEToDefaults()
            reopened.interpolationBackend = .rifeMetalFast
            precondition(reopened.interpolationFlowResolution == .p1080)
        }
        precondition(RIFEModelChoice.v426.compiledVariant(resolution: .p576) == "rife_426_fp16_576p_blocks")
        precondition(RIFEModelChoice.v426.compiledVariant(resolution: .p720) == "rife_426_fp16_blocks_extended")
        precondition(RIFEModelChoice.v426.compiledVariant(resolution: .p1080) == "rife_426_fp16_1080p_blocks")
        precondition(RIFEModelChoice.heavy426.compiledVariant(resolution: .p1440) == nil)
        let hd = InferenceGeometry.fit(sourceWidth: 1920, sourceHeight: 1080, maxHeight: 720)
        precondition(hd.width == 1280 && hd.height == 720)
        let full = InferenceGeometry.fit(sourceWidth: 1920, sourceHeight: 1080, maxHeight: 1440)
        precondition(full.width == 1920 && full.height == 1080, "Inference quality must not upscale the source")
        let smaller = InferenceGeometry.fit(sourceWidth: 1920, sourceHeight: 1080, maxHeight: 576)
        precondition(smaller.width == 1024 && smaller.height == 576)
        print("PASS: 10 configuration groups including independent file/capture settings, one-time migration and bound processing profiles; no GPU/model execution")
    }

    static func testIndependentInputProfiles() {
        withDefaults { defaults in
            defaults.set("x2", forKey: PlaybackSettings.Key.rifeRateMode.rawValue)
            defaults.set("appleVideoToolbox", forKey: PlaybackSettings.Key.interpolationBackend.rawValue)
            defaults.set("p720", forKey: "macrife.interpolation.apple.flowResolution")
            let file = PlaybackSettings(defaults: defaults, inputKind: .videoFile)
            let capture = PlaybackSettings(defaults: defaults, inputKind: .captureCard)
            precondition(capture.rifeRateMode == .x2 && capture.interpolationFlowResolution == .p720)
            capture.interpolationBackend = .rifeMetalFast
            capture.interpolationFlowResolution = .p576
            capture.rifeRateMode = .fps60
            precondition(file.interpolationBackend == .appleVideoToolbox && file.rifeRateMode == .x2)
            precondition(file.interpolationFlowResolution == .p720)
            file.interpolationFlowResolution = .p1080
            let reopened = PlaybackSettings(defaults: defaults, inputKind: .captureCard)
            precondition(reopened.interpolationBackend == .rifeMetalFast && reopened.rifeRateMode == .fps60)
            precondition(reopened.interpolationFlowResolution == .p576)
            reopened.interpolationBackend = .appleVideoToolbox
            precondition(reopened.interpolationFlowResolution == .p720, "Capture must keep its copied profile after a file preference changes")
            let ui = PlaybackSettings(defaults: defaults)
            ui.selectInput(.captureCard)
            ui.rifeRateMode = .fps120
            precondition(capture.rifeRateMode == .fps120 && file.rifeRateMode == .x2)
            ui.selectInput(.videoFile)
            precondition(ui.rifeRateMode == .x2)
            capture.selectInput(.videoFile)
            precondition(capture.inputKind == .captureCard, "A processing profile must not follow UI source changes")
            file.rifeRateMode = .customFps
            file.rifeCustomTargetFps = 48
            capture.rifeRateMode = .customFps
            capture.rifeCustomTargetFps = 90
            precondition(file.interpolationTargetFrameRate(source: 24) == 48)
            precondition(capture.interpolationTargetFrameRate(source: 30) == 90)
            ui.selectInput(.captureCard)
            precondition(file.interpolationTargetFrameRate(source: 24) == 48, "Custom file targets must not follow the UI profile")
            capture.rifeRateMode = .fps120
            capture.volume = 0.4
            precondition(abs(file.volume - 0.4) < 0.001, "Volume remains a shared player control")
            file.hdrToneMapping = .off
            capture.hdrToneMapping = .aces
            precondition(file.hdrToneMapping == .off && capture.hdrToneMapping == .aces)
            capture.fake60FPSOptimization = .on
            file.fileBufferSeconds = 4
            file.fileBufferMemoryMB = 2048
            file.resetRIFEToDefaults()
            precondition(file.fileBufferSeconds == 2 && file.fileBufferMemoryMB == 1024)
            precondition(capture.fake60FPSOptimization == .on, "Video defaults must not change host30 settings")
            precondition(capture.rifeRateMode == .fps120, "Reset only the chosen input's profile")
        }
    }

    private static func withDefaults(_ body: (UserDefaults) -> Void) {
        let suite = "macrife.settings.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }
}
