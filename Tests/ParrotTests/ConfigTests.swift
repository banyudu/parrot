import Foundation
import ParrotCore
import XCTest
@testable import Parrot

final class ConfigTests: XCTestCase {
    func testBackwardCompatibleConfigDecoding() throws {
        let legacyJSON = """
        {
            "model": "mlx-community/Qwen3-ASR-0.6B-8bit",
            "hotkeyKeyCode": 54,
            "hotkeyModifiers": 0,
            "hotkeyMode": "toggle",
            "hotkeyIsMediaKey": false,
            "language": "zh",
            "copyToClipboard": false,
            "useHFMirror": true,
            "modelVariants": {},
            "polishEnabled": true,
            "polishModel": "mlx-community/Qwen3-4B-4bit",
            "streamingEnabled": true,
            "idleOffloadMinutes": 5,
            "voiceTagEnabled": true
        }
        """
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.model, "mlx-community/Qwen3-ASR-0.6B-8bit")
        XCTAssertEqual(decoded.hotkeyMode, "toggle")
        XCTAssertEqual(decoded.tapMode, .toggle)
        XCTAssertTrue(decoded.voiceTagEnabled)
        XCTAssertTrue(decoded.cjkLatinSpacing)
        XCTAssertFalse(decoded.omitFinalStop)
        XCTAssertTrue(decoded.vocabulary.isEmpty)
        XCTAssertTrue(decoded.corrections.isEmpty)
        XCTAssertTrue(decoded.keepHistory)
        XCTAssertTrue(decoded.history.isEmpty)
        XCTAssertEqual(decoded.preferredInputDeviceUID, "")
        XCTAssertTrue(decoded.soundFeedbackEnabled)
        XCTAssertTrue(decoded.contextBiasingEnabled)
        XCTAssertTrue(decoded.autoLearnEnabled)
        XCTAssertFalse(decoded.collectTrainingSamples)
        XCTAssertEqual(decoded.customASRModelPath, "")
    }

    func testDefaultConfigUsesSmartMode() {
        let cfg = AppConfig()
        XCTAssertEqual(cfg.tapMode, .smart)
        XCTAssertTrue(cfg.cjkLatinSpacing)
        XCTAssertFalse(cfg.omitFinalStop)
        XCTAssertTrue(cfg.soundFeedbackEnabled)
        XCTAssertTrue(cfg.contextBiasingEnabled)
        XCTAssertTrue(cfg.autoLearnEnabled)
        XCTAssertFalse(cfg.collectTrainingSamples)
    }
}
