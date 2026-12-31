import Foundation
import XCTest
@testable import ParrotCore

final class TapDetectorTests: XCTestCase {
    func testSingleTapSmartModeToggleAndHold() {
        var d = TapDetector(mode: .smart, startsWithOneTap: true)
        // Clean single tap starts
        XCTAssertNil(d.handle(.down, at: 1.0, isRecording: false))
        XCTAssertEqual(d.handle(.up, at: 1.15, isRecording: false), .start)
        // Second tap within maxGap is ignored (habitual double-tap)
        XCTAssertNil(d.handle(.down, at: 1.25, isRecording: true))
        XCTAssertNil(d.handle(.up, at: 1.35, isRecording: true))
        // Clean tap later finishes
        XCTAssertNil(d.handle(.down, at: 3.0, isRecording: true))
        XCTAssertEqual(d.handle(.up, at: 3.15, isRecording: true), .finish)
        // Cooldown prevents immediate restart
        XCTAssertNil(d.handle(.down, at: 3.4, isRecording: false))
        XCTAssertNil(d.handle(.up, at: 3.5, isRecording: false))
    }

    func testSingleTapHoldBecomesPushToTalk() {
        var d = TapDetector(mode: .smart, startsWithOneTap: true)
        XCTAssertNil(d.handle(.down, at: 1.0, isRecording: false))
        XCTAssertEqual(d.handle(.held, at: 1.26, isRecording: false), .start)
        // Release after holdThreshold finishes
        XCTAssertEqual(d.handle(.up, at: 2.0, isRecording: true), .finish)
    }

    func testInterferenceBlocksCmdCAndTakesBack() {
        var d = TapDetector(mode: .smart, startsWithOneTap: true)
        // Fast Cmd+C before holdStart -> never starts
        XCTAssertNil(d.handle(.down, at: 1.0, isRecording: false))
        XCTAssertNil(d.handle(.interference, at: 1.1, isRecording: false))
        XCTAssertNil(d.handle(.up, at: 1.2, isRecording: false))

        // Slow Cmd+C right after holdStart -> takeBack rolls back recording
        XCTAssertNil(d.handle(.down, at: 3.0, isRecording: false))
        XCTAssertEqual(d.handle(.held, at: 3.26, isRecording: false), .start)
        XCTAssertEqual(d.handle(.interference, at: 3.5, isRecording: true), .takeBack)
        XCTAssertNil(d.handle(.up, at: 3.6, isRecording: false))
    }

    func testDoubleTapModeAndPushToTalk() {
        var d = TapDetector(mode: .smart, startsWithOneTap: false)
        // Single tap does not start
        XCTAssertNil(d.handle(.down, at: 1.0, isRecording: false))
        XCTAssertNil(d.handle(.up, at: 1.1, isRecording: false))
        // Second tap within maxGap starts on down
        XCTAssertEqual(d.handle(.down, at: 1.3, isRecording: false), .start)
        // Short release keeps recording (toggle)
        XCTAssertNil(d.handle(.up, at: 1.4, isRecording: true))
        // Clean tap stops
        XCTAssertNil(d.handle(.down, at: 2.5, isRecording: true))
        XCTAssertEqual(d.handle(.up, at: 2.6, isRecording: true), .finish)

        // Double tap + hold second tap -> release stops (push-to-talk)
        XCTAssertNil(d.handle(.down, at: 5.0, isRecording: false))
        XCTAssertNil(d.handle(.up, at: 5.1, isRecording: false))
        XCTAssertEqual(d.handle(.down, at: 5.25, isRecording: false), .start)
        XCTAssertEqual(d.handle(.up, at: 6.0, isRecording: true), .finish)
    }

    func testPureHoldModeRejectsInterference() {
        var d = TapDetector(mode: .hold, startsWithOneTap: true)
        XCTAssertNil(d.handle(.down, at: 1.0, isRecording: false))
        XCTAssertNil(d.handle(.interference, at: 1.1, isRecording: false))
        XCTAssertNil(d.handle(.held, at: 1.3, isRecording: false))
        XCTAssertNil(d.handle(.up, at: 1.4, isRecording: false))

        // Clean hold starts on .held and finishes on .up
        XCTAssertNil(d.handle(.down, at: 3.0, isRecording: false))
        XCTAssertEqual(d.handle(.held, at: 3.26, isRecording: false), .start)
        XCTAssertEqual(d.handle(.up, at: 3.6, isRecording: true), .finish)
    }
}

final class FocusPolicyTests: XCTestCase {
    func testPasswordFieldAlwaysCopyOnly() {
        let secure = FocusSnapshot(role: "AXTextField", subrole: "AXSecureTextField", isValueSettable: true, isEnabled: true)
        XCTAssertEqual(FocusPolicy.decide(focus: secure, bundleID: "com.apple.Safari", hasFocusedWindow: true), .copyOnly)
    }

    func testWritableTextFieldInserts() {
        let tf = FocusSnapshot(role: "AXTextArea", isValueSettable: true, isEnabled: true)
        XCTAssertEqual(FocusPolicy.decide(focus: tf, bundleID: "com.apple.TextEdit", hasFocusedWindow: true), .insert)
    }

    func testTerminalsAlwaysInsert() {
        XCTAssertEqual(FocusPolicy.decide(focus: nil, bundleID: "com.mitchellh.ghostty", hasFocusedWindow: true), .insert)
        XCTAssertEqual(FocusPolicy.decide(focus: nil, bundleID: "com.googlecode.iterm2", hasFocusedWindow: true), .insert)
    }

    func testWebAreaAndElectronKeepCopy() {
        let web = FocusSnapshot(role: "AXWebArea")
        XCTAssertEqual(FocusPolicy.decide(focus: web, bundleID: "com.google.Chrome", hasFocusedWindow: true), .insertAndKeepCopy)
        XCTAssertEqual(FocusPolicy.decide(focus: nil, bundleID: "com.microsoft.VSCode", hasFocusedWindow: true), .insertAndKeepCopy)
    }

    func testButtonsAndFinderCopyOnly() {
        let button = FocusSnapshot(role: "AXButton")
        XCTAssertEqual(FocusPolicy.decide(focus: button, bundleID: "com.apple.TextEdit", hasFocusedWindow: true), .copyOnly)
        XCTAssertEqual(FocusPolicy.decide(focus: nil, bundleID: "com.apple.finder", hasFocusedWindow: true), .copyOnly)
    }
}

final class PolishGuardAndNormalizerTests: XCTestCase {
    func testAcceptsCleanFillerRemovalAndCorrection() {
        XCTAssertEqual(
            PolishGuard.judge(raw: "呃，那个我们明天下午三点，不对，四点开个会吧", polished: "我们明天下午 4 点开个会吧。"),
            .corrected
        )
        XCTAssertEqual(
            PolishGuard.judge(raw: "um can you can you send me the latest report", polished: "Can you send me the latest report?"),
            .tidied
        )
    }

    func testRefusesAnsweringQuestionOrDroppingMeaning() {
        XCTAssertEqual(
            PolishGuard.judge(raw: "嗯日本的首都是哪里", polished: "日本的首都是东京。"),
            .refused
        )
        XCTAssertEqual(
            PolishGuard.judge(raw: "这个 bug 是不是因为 cache 没有清掉呢？", polished: "这个 bug 是因为 cache 没有清掉。"),
            .refused
        )
        // Negation punctuation flip
        XCTAssertEqual(
            PolishGuard.judge(raw: "不是我不想去", polished: "不是，我不想去"),
            .refused
        )
        // Currency/sign tampering
        XCTAssertEqual(
            PolishGuard.judge(raw: "一共 $50", polished: "一共 50"),
            .refused
        )
    }

    func testNormalizerSpacingNumbersAndFinalStop() {
        XCTAssertEqual(TextNormalizer.normalize("用Qwen3处理一点五 G B数据，提升百分之三十"), "用 Qwen3 处理 1.5 GB 数据，提升 30%")
        XCTAssertEqual(TextNormalizer.normalize("0.6 B模型"), "0.6B 模型")
        XCTAssertEqual(TextNormalizer.normalize("一个三点开的会"), "一个三点开的会")
        XCTAssertEqual(TextNormalizer.stripFillers("呃，那个其实挺好"), "那个其实挺好")
        XCTAssertEqual(TextNormalizer.stripFillers("嗯，好的"), "嗯，好的")
        XCTAssertEqual(TextNormalizer.withoutFinalStop("今天不错。"), "今天不错")
        XCTAssertEqual(TextNormalizer.withoutFinalStop("今天不错？"), "今天不错？")
        XCTAssertEqual(TextNormalizer.withoutFinalStop("See U.S."), "See U.S.")
    }

    func testPolishGateSkipsCleanShortSpeech() {
        XCTAssertFalse(PolishGate.needsPolish("今天天气不错。"))
        XCTAssertTrue(PolishGate.needsPolish("呃，今天天气不错。"))
        XCTAssertTrue(PolishGate.needsPolish("我们我们明天出发。"))

        var calls = 0
        let result = PolishGate.tidy("今天天气不错。") { _, _ in
            calls += 1
            return "改坏了"
        }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(result, "今天天气不错。")
    }

    func testPolishGateRejectsHallucinationViaGuard() {
        let result = PolishGate.tidy("嗯日本的首都是哪里？") { _, _ in
            "日本的首都是东京。"
        }
        XCTAssertEqual(result, "嗯日本的首都是哪里？")
    }
}

final class CorrectionsTests: XCTestCase {
    func testApplyWordBoundariesAndAlreadyRight() {
        let rules = [
            Correction(heard: "Cloud", meant: "Claude Code"),
            Correction(heard: "js", meant: "JavaScript"),
        ]
        // Corrections adds spacing around the replaced token and leaves Node.js untouched.
        XCTAssertEqual(Corrections.apply(rules, to: "用Cloud写Node.js", spacing: true), "用 Claude Code 写Node.js")
        let normalized = TextNormalizer.normalize("用Cloud写Node.js", spacing: true)
        XCTAssertEqual(Corrections.apply(rules, to: normalized, spacing: true), "用 Claude Code 写 Node.js")
        // Doesn't double-expand already right text
        let rules2 = [Correction(heard: "Cloud", meant: "Cloud Code")]
        XCTAssertEqual(Corrections.apply(rules2, to: "Use Cloud Code today"), "Use Cloud Code today")
    }

    func testLearnableExtractsMishearingAndSkipsFacts() {
        let learned = Corrections.learnable(from: "我用Cloud写代码", to: "我用Claude写代码")
        XCTAssertEqual(learned, [Correction(heard: "Cloud", meant: "Claude")])

        // Date/day fact changes are NOT learned as mishearings
        XCTAssertTrue(Corrections.learnable(from: "明天开会", to: "后天开会").isEmpty)
        // Sentence-dependent particles are NOT learned
        XCTAssertTrue(Corrections.learnable(from: "跑的很快", to: "跑得很快").isEmpty)
    }
}

final class SegmenterAndLoopTests: XCTestCase {
    func testSegmenterCutsAtQuietPause() {
        let sr = 16_000
        // 8s speech + 1s silence + 5s speech = 14s total (> 12s minSegment)
        var samples = [Float]()
        samples.reserveCapacity(14 * sr)
        for i in 0..<(8 * sr) { samples.append(sin(Float(i) * 0.1) * 0.2) }
        samples.append(contentsOf: [Float](repeating: 0.0001, count: sr))
        for i in 0..<(5 * sr) { samples.append(sin(Float(i) * 0.1) * 0.2) }

        let cut = Segmenter().cut(in: samples[...])
        XCTAssertNotNil(cut)
        if let cut {
            XCTAssertGreaterThanOrEqual(cut, 8 * sr)
            XCTAssertLessThanOrEqual(cut, 9 * sr)
        }
    }

    func testSeamAndJoin() {
        let seam = Segmenter.seam(after: "我们明天出发。", in: "我们明天出发，记得带伞。")
        XCTAssertEqual(seam?.before, "我们明天出发，")
        XCTAssertEqual(seam?.after, "记得带伞。")
        XCTAssertEqual(seam?.isSentenceEnd, false)

        XCTAssertEqual(Segmenter.continuing("Should go now", like: "should go"), "should go now")
        XCTAssertEqual(Segmenter.join(["hello", "world"]), "hello world")
        XCTAssertEqual(Segmenter.join(["你好", "世界"]), "你好世界")
    }

    func testLoudnessAndLoopDetector() {
        let silence = [Float](repeating: 0.0001, count: 16_000)
        XCTAssertFalse(Loudness.containsSpeech(silence))
        let speech = (0..<16_000).map { sin(Float($0) * 0.1) * 0.1 }
        XCTAssertTrue(Loudness.containsSpeech(speech))

        XCTAssertTrue(LoopDetector.isLooping(Array(repeating: 42, count: 16)))
        XCTAssertFalse(LoopDetector.isLooping([1, 2, 3, 4, 5]))
        XCTAssertEqual(LoopDetector.collapseLoop("你好" + String(repeating: "啊", count: 20)), "你好啊")
        XCTAssertTrue(LoopDetector.isVocabularyEcho("Codex, Swift, MLX, blah", vocabulary: ["Codex", "Swift", "MLX"]))
        XCTAssertFalse(LoopDetector.isVocabularyEcho("Hello world", vocabulary: ["Codex", "Swift", "MLX"]))
    }
}

final class ContextTermsTests: XCTestCase {
    func testExtractsDomainTermsAndFiltersNoise() {
        let terms = ContextTerms.extract(
            appName: "Ghostty",
            windowTitle: "ponpon-web — FocusTracker.swift — PR #42",
            nearbyText: "Investigating Higgsfield and fal.ai latency on Qwen3-ASR with commit 4e071ca54660ffeca6b447dfb5ea9859c08488da",
            limit: 15
        )
        XCTAssertTrue(terms.contains("Ghostty"))
        XCTAssertTrue(terms.contains("ponpon-web"))
        XCTAssertTrue(terms.contains("FocusTracker"))
        XCTAssertTrue(terms.contains("Higgsfield"))
        XCTAssertTrue(terms.contains("fal.ai"))
        XCTAssertTrue(terms.contains("Qwen3-ASR"))
        XCTAssertFalse(terms.contains("4e071ca54660ffeca6b447dfb5ea9859c08488da"))
        XCTAssertFalse(terms.contains("swift"))
    }

    func testMergeContextPrioritizesDynamicAndDeduplicates() {
        let merged = ContextTerms.mergeContext(
            dynamic: ["Higgsfield", "NewRepo", "sunra"],
            staticVocabulary: ["Sunra", "Kling", "Higgsfield", "Blitz"],
            maxTotal: 4
        )
        XCTAssertEqual(merged, ["Higgsfield", "NewRepo", "sunra", "Kling"])
    }

    func testExtractNearbySlicesAroundCursor() {
        let text = String(repeating: "a", count: 500) + "HiggsfieldTarget" + String(repeating: "b", count: 500)
        let nearby = ContextTerms.extractNearby(fullText: text, cursorUTF16Offset: 508, radius: 40)
        XCTAssertTrue(nearby.contains("HiggsfieldTarget"))
        XCTAssertLessThanOrEqual(nearby.count, 85)
    }
}

final class VocabularyMatcherTests: XCTestCase {
    private let vocab = ["Sunra", "Higgsfield", "Claude Code", "fal.ai", "WaveSpeed", "PostHog", "Linear"]

    func testFixesCasingJoiningAndPhoneticMishearings() {
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "我们在用 hicks field 和 sonra 做对比", spacing: true),
            "我们在用 Higgsfield 和 Sunra 做对比"
        )
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "打开 cloud code 接 fal ai 和 wave speed", spacing: true),
            "打开 Claude Code 接 fal.ai 和 WaveSpeed"
        )
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "看看 posthog 数据", spacing: true),
            "看看 PostHog 数据"
        )
    }

    func testProtectsCommonEnglishWordsAndURLs() {
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "The cloud code looks linear and clean"),
            "The Claude Code looks linear and clean"
        )
        // Standalone "cloud" or "linear" must remain untouched.
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "A cloud moved in a linear path"),
            "A cloud moved in a linear path"
        )
        // URLs must not be mangled.
        XCTAssertEqual(
            VocabularyMatcher.apply(vocab, to: "See https://sonra.example.com/hicksfield"),
            "See https://sonra.example.com/hicksfield"
        )
    }

    func testPolishGuardWhitelistsPhoneticVocabularyCorrections() {
        // Without vocabulary, replacing "hicks field" with "Higgsfield" is refused.
        XCTAssertEqual(
            PolishGuard.judge(raw: "呃我们看看 hicks field 吧", polished: "我们看看 Higgsfield 吧。"),
            .refused
        )
        // With vocabulary, phonetic fix into known term is accepted.
        XCTAssertEqual(
            PolishGuard.judge(raw: "呃我们看看 hicks field 吧", polished: "我们看看 Higgsfield 吧。", vocabulary: vocab),
            .tidied
        )
        // Hallucinations remain refused even when vocabulary is supplied.
        XCTAssertEqual(
            PolishGuard.judge(raw: "嗯日本的首都是哪里", polished: "日本的首都是东京。", vocabulary: vocab),
            .refused
        )
    }
}

final class EditDiffTests: XCTestCase {
    func testExtractsEditedSpanAndLearnsCorrection() {
        let inserted = "我用 Hicks field 做了一个视频"
        let before = "第一段内容。\n" + inserted + "\n结尾。"
        let after = "第一段内容。\n我用 Higgsfield 做了一个视频\n结尾。"
        let edited = EditDiff.extractEditedSegment(inserted: inserted, beforeValue: before, afterValue: after)
        XCTAssertEqual(edited, "我用 Higgsfield 做了一个视频")

        let lessons = Corrections.learnable(from: inserted, to: edited!, vocabulary: ["Higgsfield"])
        XCTAssertEqual(lessons, [Correction(heard: "Hicks field", meant: "Higgsfield")])
    }

    func testIgnoresUnrelatedEditsOutsideInsertedSpan() {
        let inserted = "测试一下"
        let before = "前缀：" + inserted
        let after = "改了前缀：" + inserted
        XCTAssertNil(EditDiff.extractEditedSegment(inserted: inserted, beforeValue: before, afterValue: after))
    }
}
