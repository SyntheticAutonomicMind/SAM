// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework

/// The model family sampling recommendations (ModelDefaults.samplingDefaults).
///
/// Hybrid reasoning models publish different sampling setups per mode; the
/// app's generic defaults (temperature 0.7, top_p 1.0) actively degrade a
/// Qwen-family thinking model (which expects temperature 1.0 / top_p 0.95 /
/// top_k 20).
final class ModelSamplingDefaultsTests: XCTestCase {

    func testQwenThinkingDefaults() {
        let preset = ModelDefaults.samplingDefaults(forModel: "remote_llama/qwen4-35b-a3b", thinking: true)
        XCTAssertNotNil(preset)
        XCTAssertEqual(preset?.temperature, 1.0)
        XCTAssertEqual(preset?.topP, 0.95)
        XCTAssertEqual(preset?.topK, 20)
        XCTAssertEqual(preset?.minP, 0.0)
    }

    func testQwenNonThinkingDefaults() {
        let preset = ModelDefaults.samplingDefaults(forModel: "Qwen4-35B-A3B", thinking: false)
        XCTAssertNotNil(preset)
        XCTAssertEqual(preset?.temperature, 0.7)
        XCTAssertEqual(preset?.topP, 0.8)
        XCTAssertEqual(preset?.topK, 20)
    }

    func testUnknownFamilyHasNoPreset() {
        XCTAssertNil(ModelDefaults.samplingDefaults(forModel: "remote_llama/some-local-model", thinking: true),
                     "no recommendation for a model the table does not know")
        XCTAssertNil(ModelDefaults.samplingDefaults(forModel: "", thinking: true))
    }
}