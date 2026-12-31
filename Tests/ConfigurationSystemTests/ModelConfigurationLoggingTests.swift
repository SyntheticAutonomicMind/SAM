// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// ModelConfigurationManager lookups: an empty model name is not a lookup, and
/// an unknown model (a local server model - the bundled config only describes
/// hosted models) is looked up on every request, so it must not warn each time.
final class ModelConfigurationLoggingTests: XCTestCase {

    func testEmptyModelNameReturnsNil() {
        XCTAssertNil(ModelConfigurationManager.shared.getConfiguration(for: ""))
        XCTAssertNil(ModelConfigurationManager.shared.getContextWindow(for: ""))
    }

    func testUnknownModelStillReturnsNil() {
        XCTAssertNil(ModelConfigurationManager.shared.getConfiguration(for: "remote_llama/Qwen3.8 Flash Next"))
        XCTAssertNil(ModelConfigurationManager.shared.getContextWindow(for: "remote_llama/Qwen3.8 Flash Next"))
    }

    func testKnownModelStillResolves() {
        // claude is in the bundled config's family patterns
        XCTAssertNotNil(ModelConfigurationManager.shared.getConfiguration(for: "claude-sonnet-4.5"))
    }
}
