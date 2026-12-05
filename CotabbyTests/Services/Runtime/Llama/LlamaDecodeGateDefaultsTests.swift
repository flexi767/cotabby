import Foundation
import XCTest
@testable import Cotabby

/// Tests the `defaults write` escape hatches for the decode gates against an isolated suite, so
/// the confidence floor and the argmax-EOG stop are provably adjustable in the field without a
/// rebuild (and without touching process-global defaults from the test host).
@MainActor
final class LlamaDecodeGateDefaultsTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = IsolatedUserDefaults.make()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    /// The gate ships OFF: a -1.5 floor withheld ~56% of real completions, so confidence
    /// suppression is opt-in until it is recalibrated against real usage. -infinity also turns off
    /// the per-token logprob computation, so this lock guards both the coverage and the latency.
    func test_confidenceFloor_shippedOff_byDefault() {
        XCTAssertEqual(LlamaSuggestionEngine.defaultConfidenceFloor, -.infinity)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -.infinity)
    }

    func test_confidenceFloor_overrideWins_includingDisable() {
        defaults.set(-0.8, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -0.8)

        defaults.set(-Double.infinity, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        XCTAssertEqual(LlamaSuggestionEngine.resolvedConfidenceFloor(defaults), -.infinity)
    }

    func test_newWordRequestsMustClearTheHigherBar() {
        let afterSpace = request(precedingText: "see you ")
        let midWord = request(precedingText: "see you tomo")

        XCTAssertEqual(LlamaSuggestionEngine.confidenceFloor(for: afterSpace, defaults: defaults), -0.5)
        XCTAssertEqual(LlamaSuggestionEngine.confidenceFloor(for: midWord, defaults: defaults), -.infinity)
        XCTAssertTrue(LlamaSuggestionEngine.withholdsPartials(for: afterSpace, defaults: defaults))
        XCTAssertFalse(LlamaSuggestionEngine.withholdsPartials(for: midWord, defaults: defaults))
    }

    func test_newWordBarNeverLowersTheGeneralOne_andCanBeSwitchedOff() {
        let afterSpace = request(precedingText: "see you ")
        defaults.set(-0.2, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        XCTAssertEqual(LlamaSuggestionEngine.confidenceFloor(for: afterSpace, defaults: defaults), -0.2)
        XCTAssertFalse(LlamaSuggestionEngine.withholdsPartials(for: afterSpace, defaults: defaults))

        defaults.set(-1.0, forKey: LlamaSuggestionEngine.confidenceFloorOverrideKey)
        defaults.set(-100.0, forKey: LlamaSuggestionEngine.newWordConfidenceFloorKey)
        XCTAssertEqual(LlamaSuggestionEngine.confidenceFloor(for: afterSpace, defaults: defaults), -1.0)
        XCTAssertFalse(LlamaSuggestionEngine.withholdsPartials(for: afterSpace, defaults: defaults))
    }

    func test_waitingAcceptKeyIgnoresBothBars() {
        var insisting = request(precedingText: "see you ")
        insisting.insists = true

        XCTAssertEqual(LlamaSuggestionEngine.confidenceFloor(for: insisting, defaults: defaults), -.infinity)
        XCTAssertFalse(LlamaSuggestionEngine.withholdsPartials(for: insisting, defaults: defaults))
    }

    private func request(precedingText: String) -> SuggestionRequest {
        CotabbyTestFixtures.suggestionRequest(prefixText: precedingText)
    }

    func test_argmaxStop_onByDefault_andDisableToggleWorks() {
        XCTAssertTrue(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG(defaults))

        defaults.set(true, forKey: LlamaSuggestionEngine.argmaxStopDisabledKey)
        XCTAssertFalse(LlamaSuggestionEngine.resolvedStopAtArgmaxEOG(defaults))
    }

    /// The runtime unloads an idle model after ten minutes unless `defaults write` says otherwise.
    func test_idleUnloadDelay_defaultsToTenMinutes() {
        XCTAssertEqual(LlamaRuntimeManager.idleUnloadDelay(from: defaults), .seconds(600))
    }

    func test_idleUnloadDelay_overrideWins() {
        defaults.set(90, forKey: LlamaRuntimeManager.idleUnloadSecondsDefaultsKey)
        XCTAssertEqual(LlamaRuntimeManager.idleUnloadDelay(from: defaults), .seconds(90))
    }

    /// Zero (or a negative value) keeps the model loaded for the app's lifetime.
    func test_idleUnloadDelay_zeroDisables() {
        defaults.set(0, forKey: LlamaRuntimeManager.idleUnloadSecondsDefaultsKey)
        XCTAssertNil(LlamaRuntimeManager.idleUnloadDelay(from: defaults))
        defaults.set(-5, forKey: LlamaRuntimeManager.idleUnloadSecondsDefaultsKey)
        XCTAssertNil(LlamaRuntimeManager.idleUnloadDelay(from: defaults))
    }
}
